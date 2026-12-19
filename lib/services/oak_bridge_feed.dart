/// OAK-D Pro bridge feed for the chat harness vision layer.
///
/// Client for the existing Python DepthAI bridge
/// (`outride-open-sdk-integrations/field_kit/oak_depthai_bridge/oak_bridge.py`).
/// The bridge runs on the Windows/Linux field PC next to the camera
/// (or `--simulate`, no camera) and emits Sensor Protocol datagrams
/// on UDP 49160 — one detection yields up to three:
///
///     {"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:field-1",
///      "t":1796100000,"zone":"air","zone_label":"airplane","confidence":0.82}
///     {"type":"sensor_obs","obs":"RANGE","sensor":"hub:oak-d:field-1",
///      "t":1796100000,"dist_m":8.4,"angle_deg":12.3}
///     {"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:field-1",
///      "t":1796100000,"bearing_deg":12.3,"confidence":0.82}
///
/// MOTION is always emitted; RANGE only when stereo depth is valid
/// (700–12000 mm); BEARING always, from spatial coordinates when
/// depth is valid, from the box centre + HFOV otherwise. The parser
/// below reads exactly that format — nothing else.
///
/// Transport: UDP 49160 is a SHARED socket in this app
/// ([NodeUdpHub] — GenericSensorDriver already listens on it), so
/// this feed subscribes to the hub instead of binding the port
/// itself. Binding it again would fail; the feed degrades to
/// "OAK bridge not connected" when the hub cannot bind, never a
/// crash. The bridge's status endpoint (GET http://127.0.0.1:49164/status)
/// is the liveness check.
///
/// Person boundary: the bridge's own `--simulate` set includes a
/// person at 5 m. Person-class datagrams are parsed (the feed must
/// know a person was seen, to report "motion detected (class
/// withheld)") but the [VisionService] person filter drops them
/// before storage/narration — see chat_vision.dart.
///
/// Tonight's test path (see docs/vision-layer.md): run
/// RUN_OAK_BRIDGE.bat on Windows, app connects to the bridge, Qwen
/// narrates detections.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'chat_vision.dart';
import 'node_udp_hub.dart';

/// The bridge's HTTP status endpoint (oak_bridge.py `--status-port`).
const int oakBridgeStatusPort = 49164;

/// Default sensor id prefix for OAK bridge datagrams.
const String oakBridgeSensorPrefix = 'hub:oak-d:';

/// Parses oak_bridge.py Sensor Protocol datagrams into
/// [VisionDetection]s. Pure and synchronous — the unit-test seam.
///
/// One detection = one MOTION + optional RANGE + one BEARING sharing
/// the same `sensor` + `t`. Datagrams arrive in that order; the
/// detection is emitted when its BEARING arrives. A MOTION whose
/// BEARING never arrives is flushed by [flushPending] (or by the
/// next MOTION with a different timestamp) with bearing null and
/// range null — an RGB-only detection is still a detection, never
/// dropped silently.
///
/// A MOTION may also carry `"simulated": true` (mock / test
/// traffic) and a `"model"` id — both passed through leniently
/// (absent = live traffic, unknown model). They feed the fleet
/// fields ([VisionDetection.fleetFields]).
class OakBridgeParser {
  OakBridgeParser({this.cameraHeadingDeg});

  /// Compass heading the camera faces (oak_bridge.py `--heading`),
  /// when the operator configured one. The bridge already rotates
  /// spatial bearings by its own heading, so this is only stamped
  /// onto the detection as its camera heading — null when
  /// unconfigured, never a guessed 0°.
  final double? cameraHeadingDeg;

  final Map<String, _PendingDetection> _pending = {};

  int _parseErrors = 0;
  int get parseErrors => _parseErrors;

  /// Feed one datagram's text; returns detections completed by it
  /// (usually zero or one). Never throws — bad datagrams are counted
  /// and dropped.
  List<VisionDetection> feed(String text) {
    try {
      return _feedInner(text);
    } catch (_) {
      _parseErrors++;
      return const [];
    }
  }

  List<VisionDetection> _feedInner(String text) {
    final t = text.trim();
    if (!t.startsWith('{')) return const [];
    final decoded = jsonDecode(t);
    if (decoded is! Map<String, dynamic>) return const [];
    if (decoded['type'] != 'sensor_obs') return const [];
    final sensor = '${decoded['sensor'] ?? ''}';
    if (!sensor.startsWith(oakBridgeSensorPrefix)) return const [];
    final obs = '${decoded['obs'] ?? ''}';
    final ts = decoded['t'];
    if (ts is! num) return const [];
    final key = '$sensor|${ts.toString()}';

    switch (obs) {
      case 'MOTION':
        final label = '${decoded['zone_label'] ?? ''}'.trim().toLowerCase();
        final conf = decoded['confidence'];
        // Invalid values are errors, not silent drops: feed() counts
        // them in parseErrors so a corrupt bridge is visible.
        if (label.isEmpty) throw const FormatException('empty zone_label');
        if (conf is! num || conf < 0 || conf > 1) {
          throw FormatException('confidence out of range: $conf');
        }
        // A new MOTION with a different timestamp flushes any stale
        // pending detection from an earlier timestamp.
        final flushed = _flushExcept(key);
        _pending[key] = _PendingDetection(
          sensor: sensor,
          label: label,
          confidence: conf.toDouble(),
          timestamp: DateTime.fromMillisecondsSinceEpoch(
              (ts.toDouble() * 1000).round()),
          model: decoded['model'] is String &&
                  ('${decoded['model']}').trim().isNotEmpty
              ? '${decoded['model']}'.trim()
              : null,
          simulated: decoded['simulated'] == true,
          cameraHeadingDeg: cameraHeadingDeg,
        );
        return flushed;
      case 'RANGE':
        final pending = _pending[key];
        if (pending == null) return const [];
        final distM = decoded['dist_m'];
        if (distM is! num || distM <= 0) return const [];
        final rangeMm = (distM.toDouble() * 1000).round();
        // Range rule: only inside the trusted stereo window; outside
        // it the bridge should not have sent RANGE, but if it did,
        // drop the range — never surface an out-of-window range.
        pending.rangeMm =
            depthIsValid(rangeMm) ? rangeMm : null;
        return const [];
      case 'BEARING':
        final pending = _pending.remove(key);
        if (pending == null) return const [];
        final bearing = decoded['bearing_deg'];
        if (bearing is! num) {
          throw FormatException('bearing_deg not a number: $bearing');
        }
        // bearing_relative: signed offset from camera centre,
        // NOT compass (OAK4 app with no heading configured).
        // Never let it be narrated/corroborated as compass.
        if (decoded['bearing_relative'] == true) {
          var rel = bearing.toDouble() % 360;
          if (rel > 180) rel -= 360;
          return [
            pending.toDetection(bearingDeg: rel, bearingIsCompass: false)
          ];
        }
        return [pending.toDetection(bearingDeg: bearing.toDouble())];
      default:
        return const [];
    }
  }

  List<VisionDetection> _flushExcept(String keepKey) {
    final out = <VisionDetection>[];
    final stale = _pending.keys.where((k) => k != keepKey).toList();
    for (final k in stale) {
      out.add(_pending.remove(k)!.toDetection(bearingDeg: null));
    }
    return out;
  }

  /// Flush every pending MOTION as a bearing-less detection.
  List<VisionDetection> flushPending() {
    final out = _pending.values
        .map((p) => p.toDetection(bearingDeg: null))
        .toList();
    _pending.clear();
    return out;
  }

  int get pendingCount => _pending.length;
}

class _PendingDetection {
  _PendingDetection({
    required this.sensor,
    required this.label,
    required this.confidence,
    required this.timestamp,
    this.model,
    this.simulated = false,
    this.cameraHeadingDeg,
  });

  final String sensor;
  final String label;
  final double confidence;
  final DateTime timestamp;
  final String? model;
  final bool simulated;
  final double? cameraHeadingDeg;
  int? rangeMm;

  VisionDetection toDetection(
          {required double? bearingDeg, bool? bearingIsCompass}) =>
      VisionDetection(
        cocoClass: label,
        confidence: confidence,
        // The bridge UDP datagrams carry no bbox — bearing (and
        // range, when depth is valid) is the geometry. bbox stays null.
        bbox: null,
        bearingDeg: bearingDeg,
        bearingIsCompass: bearingIsCompass ?? bearingDeg != null,
        rangeMm: rangeMm,
        source: sensor,
        timestamp: timestamp,
        model: model,
        simulated: simulated,
        cameraHeadingDeg: cameraHeadingDeg,
      );
}

/// Status payload from GET /status on the bridge (oak_bridge.py
/// `_StatusHandler`): service, instance, detections count,
/// last_label, uptime. Parsed leniently; null on any failure.
class OakBridgeStatus {
  const OakBridgeStatus({
    required this.instance,
    required this.detections,
    this.lastLabel,
    this.uptimeSeconds,
  });

  final String instance;
  final int detections;
  final String? lastLabel;
  final double? uptimeSeconds;

  static OakBridgeStatus? tryParse(String body) {
    try {
      final d = jsonDecode(body);
      if (d is! Map<String, dynamic>) return null;
      if (d['service'] != 'oak-d') return null;
      final det = d['detections'];
      if (det is! num) return null;
      final up = d['uptime_s'];
      return OakBridgeStatus(
        instance: '${d['instance'] ?? ''}',
        detections: det.toInt(),
        lastLabel: d['last_label'] == null ? null : '${d['last_label']}',
        uptimeSeconds: up is num ? up.toDouble() : null,
      );
    } catch (_) {
      return null;
    }
  }
}

/// [VisionFeed] backed by the OAK DepthAI bridge.
///
/// Subscribes to the shared [NodeUdpHub] (UDP 49160) — it does NOT
/// bind the port itself. When the hub cannot bind, or the bridge
/// status endpoint never answers, the feed reports
/// "OAK bridge not connected" and emits nothing. Connection failure
/// degrades, never crashes.
class OakBridgeFeed implements VisionFeed {
  OakBridgeFeed({
    this.statusHost = '127.0.0.1',
    this.statusPort = oakBridgeStatusPort,
    this.instanceLabel = 'OAK-D Pro',
    double? cameraHeadingDeg,
  }) : _parser = OakBridgeParser(cameraHeadingDeg: cameraHeadingDeg);

  final String statusHost;
  final int statusPort;
  final String instanceLabel;

  final OakBridgeParser _parser;
  final StreamController<VisionDetection> _out =
      StreamController<VisionDetection>.broadcast();

  /// Camera announces from the bridge (`sensor_announce`, kind
  /// `camera` — see [parseVisionCameraAnnounceJson]). The
  /// [VisionService] subscribes at attach time and registers
  /// them; detector health rides on the announce.
  final StreamController<VisionCameraState> _announces =
      StreamController<VisionCameraState>.broadcast();

  @override
  Stream<VisionCameraState> get cameraAnnounces => _announces.stream;

  bool _listening = false;
  bool _bridgeSeen = false;
  DateTime? _lastDatagramAt;
  String? _lastError;

  @override
  String get feedId => 'oak-bridge';

  @override
  String get label => instanceLabel;

  @override
  bool get available => _bridgeSeen;

  @override
  String get statusLine {
    if (_bridgeSeen) {
      return 'OAK bridge connected (UDP 49160)';
    }
    if (_lastError != null) return 'OAK bridge not connected: $_lastError';
    return 'OAK bridge not connected — run RUN_OAK_BRIDGE.bat on the '
        'field PC (or --simulate) and the app picks it up on UDP 49160.';
  }

  @override
  Stream<VisionDetection> get detections => _out.stream;

  int get parseErrors => _parser.parseErrors;

  /// Liveness check against the bridge status endpoint. Returns the
  /// status, or null when the bridge is absent/unreachable. Never
  /// throws.
  Future<OakBridgeStatus?> checkStatus() async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(
          Uri.parse('http://$statusHost:$statusPort/status'));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200) return null;
      final body = await resp.transform(utf8.decoder).join();
      return OakBridgeStatus.tryParse(body);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  void _onDatagram(String text) {
    _lastDatagramAt = DateTime.now();
    // Camera announces ride the same hub as the sightings — the
    // bridge announces on start (and re-announces on its cadence).
    // A datagram that is not an announce falls through to the
    // sighting parser below.
    try {
      final decoded = jsonDecode(text.trim());
      if (decoded is Map<String, dynamic>) {
        final announce =
            parseVisionCameraAnnounceJson(decoded);
        if (announce != null) {
          _bridgeSeen = true;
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
        _out.add(d);
      }
    } else if (text.contains(oakBridgeSensorPrefix)) {
      // Bridge traffic seen even if this datagram completed nothing.
      _bridgeSeen = true;
    }
  }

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
    // Best-effort liveness probe; absence is not an error.
    final status = await checkStatus();
    if (status != null) _bridgeSeen = true;
  }

  @override
  Future<void> stop() async {
    if (!_listening) return;
    _listening = false;
    _bridgeSeen = false;
    // A lone MOTION whose BEARING never arrived is still a
    // detection — flush it instead of stranding it in _pending.
    for (final d in _parser.flushPending()) {
      _out.add(d);
    }
    NodeUdpHub.release(_onDatagram);
    // The broadcast controller stays open so start() can run again;
    // dispose() closes it for good.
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

  DateTime? get lastDatagramAt => _lastDatagramAt;
}
