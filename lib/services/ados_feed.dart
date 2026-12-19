/// Altnautica ADOS telemetry + vision ingest (EXPERIMENTAL,
/// 2026-12-11).
///
/// ADOS Drone Agent (github.com/altnautica/ADOSDroneAgent,
/// GPL-3.0-or-later) is a companion-computer agent for
/// software-defined drones. It is a full flight-control platform;
/// the defensive boundary lives entirely here: this feed issues
/// GET requests only, to three read routes on the agent HTTP API
/// (default port 8080, X-ADOS-Key header):
///   GET /api/telemetry
///   GET /api/vision/detections/latest
///   GET /api/swarm/neighbors
/// No command, parameter, gimbal, mission, or plugin route is
/// ever called; the MAVLink WebSocket / raw MAVLink proxies are
/// never opened (bidirectional command paths). The stored pairing
/// key is command-capable upstream (no read-only scope found), so
/// it lives in secure storage only and the GET-only discipline is
/// the safety property — reviewed as such.
///
/// Mapping honesty:
///  - vision detections with a geographic world_pos near ownship
///    corroborate/upgrade only (+0.10 class, freshness-weighted);
///    ENU-vs-geo ambiguity is gated by proximity to ownship;
///  - bbox-only detections have no honest position or bearing and
///    never corroborate (counted, shown in status);
///  - depth-only detections are range-without-angle, never voted;
///  - ownship + swarm neighbors are cooperative self-reports:
///    counted/listed, never voted (no double-count with MAVLink,
///    no friendly-position boost);
///  - stale/unavailable vision is data, not "nothing detected";
///  - ts_ms is host monotonic, never wall clock: receive time is
///    the observation time.
/// Untested against a live ADOS node.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import 'cooperative_feed.dart' show haversineM;

/// One positioned ADOS vision detection.
class AdosDetection {
  const AdosDetection({
    required this.lat,
    required this.lon,
    required this.time,
    required this.label,
    required this.confidence,
    this.cameraId = '',
    this.trackId,
  });
  final double lat;
  final double lon;
  final DateTime time;
  final String label;
  final double confidence;
  final String cameraId;
  final int? trackId;

  String get dedupeKey => 'ados:$cameraId:${trackId ?? label}';
}

/// GET-only ADOS poller. [get] is injectable for tests; the
/// default performs a real HTTP GET and nothing else.
class AdosFeed {
  AdosFeed({
    required this.host,
    this.apiKey = '',
    Future<({int status, String body})> Function(Uri uri,
            Map<String, String> headers)?
        get,
  }) : _get = get ?? _httpGet;

  /// host or host:port as entered by the operator (no scheme).
  final String host;
  final String apiKey;
  final Future<({int status, String body})> Function(
      Uri uri, Map<String, String> headers) _get;

  /// Real transport: GET only, redirects NOT followed (a 3xx
  /// could bounce the poller — key header included — to a
  /// GET-actuated command route elsewhere), body capped.
  static Future<({int status, String body})> _httpGet(
      Uri uri, Map<String, String> headers) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', uri)
        ..headers.addAll(headers)
        ..followRedirects = false;
      final streamed =
          await client.send(req).timeout(const Duration(seconds: 5));
      if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
        throw StateError(
            'HTTP ${streamed.statusCode} redirect refused');
      }
      const cap = 1024 * 1024;
      final bytes = <int>[];
      await for (final chunk in streamed.stream
          .timeout(const Duration(seconds: 5))) {
        bytes.addAll(chunk);
        if (bytes.length > cap) {
          throw StateError('ADOS response over 1 MiB refused');
        }
      }
      return (
        status: streamed.statusCode,
        body: utf8.decode(bytes, allowMalformed: true),
      );
    } finally {
      client.close();
    }
  }

  static const _secure = FlutterSecureStorage();
  static const keyName = 'ados_api_key';
  static Future<String> loadKey() async {
    try {
      return (await _secure.read(key: keyName)) ?? '';
    } catch (_) {
      return '';
    }
  }
  static Future<void> saveKey(String v) async {
    if (v.trim().isEmpty) {
      await _secure.delete(key: keyName);
    } else {
      await _secure.write(key: keyName, value: v.trim());
    }
  }

  Uri get baseUri {
    final h = host.trim();
    final withPort = h.contains(':') ? h : '$h:8080';
    return Uri.parse('http://$withPort');
  }

  String get endpointLabel => host.trim().isEmpty
      ? 'no address set'
      : 'http://${baseUri.authority}';

  Timer? _timer;
  bool _polling = false;
  bool _inFlight = false;
  void Function()? onUpdate;

  String? lastError;
  DateTime? lastOkAt;
  int polls = 0;
  int malformed = 0;
  int staleBatches = 0;
  int unpositionedDetections = 0;
  bool ownshipFix = false;
  double? ownshipLat;
  double? ownshipLon;
  int swarmNeighbors = 0;
  final List<AdosDetection> _detections = [];
  String? _lastBatchKey;

  List<AdosDetection> get detections => List.unmodifiable(_detections);
  bool get running => _polling;

  String get statusLine {
    if (host.trim().isEmpty) return 'no ADOS address set';
    if (apiKey.isEmpty) {
      return 'no API key configured (pair in Settings)';
    }
    final err = lastError;
    if (err != null) return 'ADOS poll failed: $err';
    if (lastOkAt == null) return 'ADOS not polled yet';
    final extra = [
      if (staleBatches > 0) '$staleBatches stale batch(es)',
      if (unpositionedDetections > 0)
        '$unpositionedDetections unpositioned',
      if (malformed > 0) '$malformed malformed',
    ].join(' · ');
    return 'ADOS ${ownshipFix ? 'ownship fix' : 'no ownship fix'} · '
        '${_detections.length} positioned detection(s) · '
        '$swarmNeighbors swarm neighbor(s) listed'
        '${extra.isEmpty ? '' : ' · $extra'}';
  }

  void start({Duration interval = const Duration(seconds: 2)}) {
    if (_polling) return;
    _polling = true;
    unawaited(pollOnce());
    _timer = Timer.periodic(interval, (_) => unawaited(pollOnce()));
  }

  void stop() {
    _polling = false;
    _timer?.cancel();
    _timer = null;
    _detections.clear();
  }

  Future<Map<String, dynamic>?> _getJson(String path) async {
    final uri = baseUri.resolve(path);
    final r = await _get(uri, {'X-ADOS-Key': apiKey});
    if (r.status == 401 || r.status == 403) {
      throw StateError(
          'HTTP ${r.status} — pairing key rejected (ping proves '
          'reachability, not key validity)');
    }
    if (r.status != 200) throw StateError('HTTP ${r.status} on $path');
    final d = jsonDecode(r.body);
    if (d is! Map<String, dynamic>) {
      malformed++;
      return null;
    }
    return d;
  }

  static double? _num(Object? v) =>
      v is num && v.isFinite ? v.toDouble() : null;

  /// One poll cycle. Never throws; errors land in [lastError].
  Future<void> pollOnce({DateTime? now}) async {
    if (_inFlight || host.trim().isEmpty || apiKey.isEmpty) return;
    _inFlight = true;
    polls++;
    try {
      final nowUtc = (now ?? DateTime.now()).toUtc();
      final telemetry = await _getJson('/api/telemetry');
      _parseTelemetry(telemetry);
      final vision =
          await _getJson('/api/vision/detections/latest');
      _parseVision(vision, nowUtc);
      final swarm = await _getJson('/api/swarm/neighbors');
      _parseSwarm(swarm);
      lastError = null;
      lastOkAt = nowUtc;
      // Prune detections older than the corroboration window.
      _detections.removeWhere(
          (d) => nowUtc.difference(d.time) > const Duration(seconds: 60));
    } catch (e) {
      lastError = '$e';
    } finally {
      _inFlight = false;
      onUpdate?.call();
    }
  }

  void _parseTelemetry(Map<String, dynamic>? j) {
    ownshipFix = false;
    ownshipLat = null;
    ownshipLon = null;
    if (j == null) return;
    final pos = j['position'];
    if (pos is! Map) return;
    final lat = _num(pos['lat']), lon = _num(pos['lon']);
    final ageMs = _num(j['position_age_ms']);
    if (lat == null || lon == null) return;
    if (lat == 0 && lon == 0) return;
    if (lat.abs() > 90 || lon.abs() > 180) return;
    if (ageMs == null || ageMs < 0 || ageMs > 5000) return;
    ownshipFix = true;
    ownshipLat = lat;
    ownshipLon = lon;
  }

  void _parseVision(Map<String, dynamic>? j, DateTime nowUtc) {
    if (j == null) return;
    if (j['available'] == false) return;
    if (j['stale'] == true) {
      staleBatches++;
      return;
    }
    final v = j['v'];
    if (v is num && v != 4) {
      malformed++;
      return;
    }
    final cameraId = '${j['camera_id'] ?? ''}';
    final frameId = j['frame_id'];
    final batchKey = '$cameraId:$frameId';
    if (frameId != null && batchKey == _lastBatchKey) return;
    final dets = j['detections'];
    if (dets is! List) {
      malformed++;
      return;
    }
    // No frame_id: dedupe by batch content so a frozen upstream
    // frame cannot re-stamp itself fresh every poll.
    final effectiveKey = frameId != null
        ? batchKey
        : '$cameraId:${Object.hashAll(dets.map((d) => '$d'))}';
    if (effectiveKey == _lastBatchKey) return;
    // Mark seen only after the batch shape validates, so a
    // malformed batch does not consume the frame id.
    _lastBatchKey = effectiveKey;
    for (final raw in dets.take(256)) {
      if (raw is! Map) {
        malformed++;
        continue;
      }
      if ('${raw['track_state'] ?? ''}'.toLowerCase() == 'lost') {
        continue;
      }
      String capStr(Object? v, int n) {
        final clean = '$v'
            .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ')
            .trim();
        return clean.length > n ? clean.substring(0, n) : clean;
      }

      final label = capStr(raw['class_label'] ?? 'object', 48);
      // Person boundary: never store/narrate a person detection.
      final ll = label.toLowerCase();
      if (ll == 'person' ||
          ll == 'people' ||
          ll == 'human' ||
          ll.startsWith('person_') ||
          ll.startsWith('person-')) {
        continue;
      }
      final conf = _num(raw['confidence']) ?? 0;
      final wp = raw['world_pos'];
      double? lat, lon;
      if (wp is List && wp.length >= 2) {
        lat = _num(wp[0]);
        lon = _num(wp[1]);
      }
      final positioned = lat != null &&
          lon != null &&
          !(lat == 0 && lon == 0) &&
          lat.abs() <= 90 &&
          lon.abs() <= 180 &&
          ownshipFix &&
          // ENU-vs-geo ambiguity gate: trust as geographic only
          // near ownship (~0.5 degree box).
          (lat - ownshipLat!).abs() <= 0.5 &&
          (lon - ownshipLon!).abs() <= 0.5;
      if (!positioned) {
        unpositionedDetections++;
        continue;
      }
      final trackRaw = raw['track_id'];
      _detections.add(AdosDetection(
        lat: lat,
        lon: lon,
        time: nowUtc,
        label: label.isEmpty ? 'object' : label,
        confidence: conf.clamp(0.0, 1.0),
        cameraId: cameraId.length > 48 ? cameraId.substring(0, 48) : cameraId,
        trackId: trackRaw is num ? trackRaw.toInt() : null,
      ));
      if (_detections.length > 128) _detections.removeAt(0);
    }
  }

  void _parseSwarm(Map<String, dynamic>? j) {
    swarmNeighbors = 0;
    if (j == null) return;
    final list = j['neighbors'] ?? j['peers'];
    if (list is List) {
      swarmNeighbors = list.where((n) {
        if (n is! Map) return false;
        if (n['gps_ok'] != true) return false;
        final age = _num(n['age_ms']);
        return age == null || age <= 5000;
      }).length;
    }
  }

  /// Best positioned-detection coincidence, +0.10 class.
  ({AdosDetection det, double distanceM, double freshness01})?
      bestCoincidence({
    required double lat,
    required double lon,
    required DateTime now,
    required double radiusM,
  }) {
    final nowUtc = now.toUtc();
    ({AdosDetection det, double distanceM, double freshness01})? best;
    for (final d in _detections) {
      if (d.confidence < 0.3) continue;
      final age = nowUtc.difference(d.time);
      if (age.isNegative || age > const Duration(seconds: 60)) continue;
      final freshness =
          (1.0 - age.inMicroseconds / 60000000) * d.confidence;
      final dist = haversineM(lat, lon, d.lat, d.lon);
      if (dist > radiusM) continue;
      if (best == null || freshness > best.freshness01) {
        best = (det: d, distanceM: dist, freshness01: freshness);
      }
    }
    return best;
  }
}
