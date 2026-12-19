/// Vision-node bridge feed (`vision_bridge.py` VISION datagrams).
///
/// The Python vision-node bridge (field_kit/vision_node) emits one
/// UDP 49160 JSON datagram per RF-DETR detection:
///
///     {"type":"sensor_obs","obs":"VISION","sensor":"oak-pro-1",
///      "label":"airplane","confidence":0.87,"t":1796100000,
///      "bearing_deg":137.0,"bbox":[0.42,0.31,0.48,0.36],
///      "track_id":3,"tracker":"supervision-bytetrack",
///      "track_direction":"inbound","track_frames":5,
///      "heading_deg":137.0,"model":"rf-detr-nano"}
///
/// Tracking fields (EXPERIMENTAL, 2026-12-11): when the bridge's
/// Supervision/ByteTrack layer confirms a track, the datagram
/// carries a persistent `track_id` plus `track_direction`
/// (inbound/outbound/lateral/unknown from bbox history). The app
/// maps those straight onto [VisionDetection] so the vision layer
/// shows stable tracks instead of per-frame boxes. Absent fields =
/// untracked per-frame output (tracking off/unavailable on the
/// bridge) — parsed exactly as before, direction derived app-side
/// by [VisionMotionTracker] when it can be.
///
/// `track_image_heading_deg` (direction of travel in the image
/// plane) is deliberately NOT mapped to a compass heading: a
/// monocular feed cannot prove one. Compass bearing comes only
/// from `bearing_deg` when the bridge also sent `heading_deg`
/// (camera azimuth configured); without it the bearing is not
/// claimed as compass.
///
/// Person boundary: the bridge never emits a person detection;
/// if one arrives anyway it is parsed as the withheld class so
/// [VisionService] reports "motion detected (class withheld)" —
/// never stored, never narrated, never tracked.
///
/// Transport: shared [NodeUdpHub] (UDP 49160), like [OakBridgeFeed];
/// this feed never binds the port itself. Camera announces
/// (`sensor_announce`, kind `camera`) register through the same
/// parser the OAK feed uses; the service dedupes by sensor id.
library;

import 'dart:async';
import 'dart:convert';

import 'chat_vision.dart';
import 'node_udp_hub.dart';

/// Parses `obs:"VISION"` datagrams into [VisionDetection]s.
/// Pure and synchronous — the unit-test seam. Never throws:
/// malformed datagrams are counted and dropped.
class VisionBridgeParser {
  int _parseErrors = 0;
  int get parseErrors => _parseErrors;

  List<VisionDetection> feed(String text) {
    try {
      final d = _feedInner(text);
      return d == null ? const [] : [d];
    } catch (_) {
      _parseErrors++;
      return const [];
    }
  }

  VisionDetection? _feedInner(String text) {
    final t = text.trim();
    if (!t.startsWith('{')) return null;
    final decoded = jsonDecode(t);
    if (decoded is! Map<String, dynamic>) return null;
    if (decoded['type'] != 'sensor_obs') return null;
    if ('${decoded['obs'] ?? ''}'.toUpperCase() != 'VISION') {
      return null;
    }
    final sensorRaw = decoded['sensor'];
    final sensor = sensorRaw is String ? sensorRaw.trim() : '';
    if (sensor.isEmpty) {
      throw const FormatException('VISION datagram without sensor');
    }
    final labelRaw = decoded['label'];
    final label =
        labelRaw is String ? labelRaw.trim().toLowerCase() : '';
    if (label.isEmpty) {
      throw const FormatException('VISION datagram without label');
    }
    final conf = decoded['confidence'];
    if (conf is! num || !conf.isFinite || conf < 0 || conf > 1) {
      throw FormatException('confidence out of range: $conf');
    }
    final ts = decoded['t'];
    var timestamp = ts is num && ts.isFinite
        ? DateTime.fromMillisecondsSinceEpoch(
            (ts.toDouble() * 1000).round())
        : DateTime.now();
    // A future timestamp would pin the detection as fresh
    // indefinitely (review S8): clamp beyond small clock skew.
    final now = DateTime.now();
    if (timestamp.isAfter(now.add(const Duration(seconds: 30)))) {
      timestamp = now;
    }

    VisionBBox? bbox;
    final rawBox = decoded['bbox'];
    if (rawBox is List && rawBox.length == 4 &&
        rawBox.every((v) => v is num && v.isFinite)) {
      final b = VisionBBox(
        xmin: (rawBox[0] as num).toDouble(),
        ymin: (rawBox[1] as num).toDouble(),
        xmax: (rawBox[2] as num).toDouble(),
        ymax: (rawBox[3] as num).toDouble(),
      );
      // An invalid box is dropped, not the detection: class +
      // bearing still stand on their own.
      if (b.isValid) bbox = b;
    }

    final heading = decoded['heading_deg'];
    final headingDeg = heading is num && heading.isFinite
        ? heading.toDouble() % 360
        : null;
    final bearing = decoded['bearing_deg'];
    // Bearing is only meaningful with the camera azimuth: without
    // heading_deg its frame is unproven, and the narrator's
    // non-compass branch reads a signed right/left offset — a
    // 0..360 value there invents a direction (review B3). Withhold
    // the bearing entirely when the heading is absent.
    final bearingDeg = bearing is num &&
            bearing.isFinite &&
            headingDeg != null
        ? bearing.toDouble() % 360
        : null;

    // Range: stereo dist_m only inside the trusted depth window,
    // same rule as the OAK path. Vision's job is WHAT + DIRECTION;
    // range is data, never narrated, never fabricated.
    int? rangeMm;
    final distM = decoded['dist_m'];
    if (distM is num && distM.isFinite && distM > 0) {
      final mm = (distM.toDouble() * 1000).round();
      if (depthIsValid(mm)) rangeMm = mm;
    }

    final trackIdRaw = decoded['track_id'];
    final trackId = trackIdRaw is num &&
            trackIdRaw.isFinite &&
            trackIdRaw == trackIdRaw.roundToDouble()
        ? trackIdRaw.toInt()
        : null;

    final direction = switch (
        '${decoded['track_direction'] ?? ''}'.trim().toLowerCase()) {
      'inbound' => VisionDirection.inbound,
      'outbound' => VisionDirection.outbound,
      'lateral' => VisionDirection.lateral,
      _ => VisionDirection.unknown,
    };

    final model = decoded['model'];
    return VisionDetection(
      cocoClass: label,
      confidence: conf.toDouble(),
      bbox: bbox,
      bearingDeg: bearingDeg,
      // Present bearing is always compass here (withheld above
      // when the camera azimuth is unknown).
      bearingIsCompass: bearingDeg != null,
      direction: direction,
      rangeMm: rangeMm,
      source: sensor,
      timestamp: timestamp,
      trackId: trackId,
      model: model is String && model.trim().isNotEmpty
          ? model.trim()
          : null,
      simulated: decoded['simulated'] == true,
      cameraHeadingDeg: headingDeg,
    );
  }
}

/// [VisionFeed] backed by the Python vision-node bridge.
/// Subscribes to the shared [NodeUdpHub]; degrades to
/// not-connected, never crashes.
class VisionBridgeFeed implements VisionFeed {
  VisionBridgeFeed({this.instanceLabel = 'Vision bridge'});

  final String instanceLabel;
  final VisionBridgeParser _parser = VisionBridgeParser();
  final StreamController<VisionDetection> _out =
      StreamController<VisionDetection>.broadcast();
  final StreamController<VisionCameraState> _announces =
      StreamController<VisionCameraState>.broadcast();

  bool _listening = false;
  bool _bridgeSeen = false;
  String? _lastError;

  @override
  String get feedId => 'vision-bridge';

  @override
  String get label => instanceLabel;

  @override
  bool get available => _bridgeSeen;

  @override
  String get statusLine => _bridgeSeen
      ? 'Vision bridge connected (UDP 49160)'
      : _lastError != null
          ? 'Vision bridge not connected: $_lastError'
          : 'Vision bridge not connected — run vision_bridge.py '
              'on the field PC and the app picks it up on UDP 49160.';

  @override
  Stream<VisionDetection> get detections => _out.stream;

  @override
  Stream<VisionCameraState> get cameraAnnounces => _announces.stream;

  int get parseErrors => _parser.parseErrors;

  void _onDatagram(String text) {
    try {
      final decoded = jsonDecode(text.trim());
      if (decoded is Map<String, dynamic>) {
        final announce = parseVisionCameraAnnounceJson(decoded);
        if (announce != null) {
          // Only this bridge's announces prove THIS bridge ran:
          // its announce carries the tracking block; the OAK
          // bridge's hub:oak-d: announce does not (review S8).
          if (decoded.containsKey('tracking') ||
              !announce.sensorId.startsWith('hub:oak-d:')) {
            _bridgeSeen = true;
          }
          if (!_announces.isClosed) _announces.add(announce);
          return;
        }
      }
    } catch (_) {
      // Not JSON / not an announce — the sighting parser decides.
    }
    final dets = _parser.feed(text);
    if (dets.isNotEmpty) {
      _bridgeSeen = true;
      for (final d in dets) {
        if (!_out.isClosed) _out.add(d);
      }
    }
  }

  /// Test seam: feed one datagram without the hub.
  void datagramForTest(String text) => _onDatagram(text);

  @override
  Future<void> start() async {
    if (_listening) return;
    _listening = true;
    try {
      await NodeUdpHub.ensureListening(_onDatagram);
      if (NodeUdpHub.lastError != null) {
        _lastError = NodeUdpHub.lastError;
      }
    } catch (e) {
      _lastError = '$e';
    }
  }

  @override
  Future<void> stop() async {
    if (!_listening) return;
    _listening = false;
    _bridgeSeen = false;
    NodeUdpHub.release(_onDatagram);
  }

  @override
  void dispose() {
    if (_listening) {
      NodeUdpHub.release(_onDatagram);
      _listening = false;
    }
    _out.close();
    _announces.close();
  }
}
