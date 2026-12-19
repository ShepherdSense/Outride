/// Vision layer for the chat harness (feature/chat-harness, Dec 9 2026).
///
/// The seeing beside the talker: a detector hands the Qwen talker
/// per-frame {COCO class, confidence, bounding box} and the harness
/// turns boxes into "what + direction". Corroboration ONLY — vision
/// never creates a tripwire event, never upgrades or downgrades a
/// detection; the RF tripwire stays detection authority.
///
/// Honest scope (do not overclaim):
/// * NO verified in-app RF-DETR runtime exists for Flutter. The
///   detector here is a SEAM ([VisionDetector] + [RfDetrConfig])
///   with an honest [UnavailableDetector] fallback — not a fake
///   on-device RF-DETR. The live detector path is the OAK bridge
///   (see [OakBridgeFeed] in oak_bridge_feed.dart), where the model
///   runs on the camera's Myriad X VPU.
/// * Range is NEVER fabricated: [VisionDetection.rangeMm] is null
///   unless stereo depth is valid inside the OAK-D Pro window
///   (700–12000 mm). Without depth, a detection still carries a
///   bearing (box centre + HFOV) — never a range.
/// * PERSON BOUNDARY (hard): person-class detections are NEVER
///   surfaced, NEVER stored, NEVER narrated. [filterPersonDetections]
///   drops the COCO `person` class before anything else sees it; a
///   motion event with only a person-class detection is reported as
///   "motion detected (class withheld)" with no class, no box, no
///   identity. No facial recognition, no identification — object
///   class only.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// OAK-D Pro stereo depth, ideal window (oak_bridge.py
/// DEFAULT_DEPTH_MIN_MM / DEFAULT_DEPTH_MAX_MM). Range is only
/// trusted inside this window.
const int visionDepthMinMm = 700;
const int visionDepthMaxMm = 12000;

/// OAK-D Pro RGB horizontal field of view, degrees (oak_bridge.py
/// DEFAULT_HFOV_DEG). Used only for the box-centre bearing fallback.
const double visionDefaultHfovDeg = 69.0;

/// The COCO class that is never surfaced, stored, or narrated.
const String visionWithheldClass = 'person';

/// A detection is stale for narration after this long with no update.
/// 60 s — aligned with the vision branch (review fix 21ceb2f) and the
/// camera-announce staleness horizon below: a dead bridge must read
/// "gone quiet" on the same horizon the camera registry uses, so
/// [VisionService.visionConnected] and the integrations entry agree.
const Duration visionDetectionStaleAfter = Duration(seconds: 60);

/// Inbound/outbound relative to the camera, from bbox movement
/// across frames. `lateral` = moving across the frame with no clear
/// approach/recede; `unknown` = not enough history to say.
enum VisionDirection { inbound, outbound, lateral, unknown }

/// Normalised bounding box, 0..1 in frame coordinates. Null on a
/// detection when the source never sent a box (the OAK bridge UDP
/// datagrams carry class + bearing + range, no box).
class VisionBBox {
  const VisionBBox({
    required this.xmin,
    required this.ymin,
    required this.xmax,
    required this.ymax,
  });

  final double xmin;
  final double ymin;
  final double xmax;
  final double ymax;

  double get cx => (xmin + xmax) / 2;
  double get cy => (ymin + ymax) / 2;
  double get width => xmax - xmin;
  double get height => ymax - ymin;
  double get area => width * height;

  bool get isValid =>
      xmin >= 0 && ymin >= 0 && xmax <= 1 && ymax <= 1 && xmax > xmin && ymax > ymin;

  Map<String, double> toJson() => {
        'xmin': xmin,
        'ymin': ymin,
        'xmax': xmax,
        'ymax': ymax,
      };

  @override
  String toString() => 'bbox(${xmin.toStringAsFixed(2)},'
      '${ymin.toStringAsFixed(2)}–${xmax.toStringAsFixed(2)},'
      '${ymax.toStringAsFixed(2)})';
}

/// One visual detection, after the person filter has run.
///
/// `rangeMm` is null unless stereo depth was valid inside
/// [visionDepthMinMm]..[visionDepthMaxMm] — never invented.
/// `bearingDeg` is a compass bearing (0 = north, clockwise) when the
/// feed knows the camera heading; otherwise the bearing off the
/// camera's forward axis (0 = straight ahead). [bearingIsCompass]
/// says which.
class VisionDetection {
  VisionDetection({
    required this.cocoClass,
    required this.confidence,
    this.bbox,
    this.bearingDeg,
    this.bearingIsCompass = false,
    this.direction = VisionDirection.unknown,
    this.rangeMm,
    required this.source,
    DateTime? timestamp,
    this.trackId,
    this.model,
    this.simulated = false,
    this.camera,
    this.cameraHeadingDeg,
  }) : timestamp = timestamp ?? DateTime.fromMillisecondsSinceEpoch(0);

  final String cocoClass;
  final double confidence;
  final VisionBBox? bbox;

  /// Degrees. Compass bearing when [bearingIsCompass], else offset
  /// from the camera's forward axis (negative = left).
  final double? bearingDeg;
  final bool bearingIsCompass;
  final VisionDirection direction;

  /// Millimetres, or null when stereo depth was invalid/absent.
  /// NEVER fabricated — null means "no trustworthy range".
  final int? rangeMm;
  final String source;
  final DateTime timestamp;
  final int? trackId;

  /// Detector model id that produced this detection, e.g.
  /// `rf-detr-nano`. Null when the feed did not report one (the
  /// OAK bridge UDP datagrams carry no model field unless the
  /// bridge adds one).
  final String? model;

  /// True when the feed marked this detection simulated / test
  /// traffic. Simulated sightings show marked SIMULATED and never
  /// corroborate — they are test data, not a live sighting.
  final bool simulated;

  /// Camera that produced this sighting (identity + capabilities
  /// only), stamped at ingest from the service's camera registry
  /// when the source sensor id matches a registered camera. Null
  /// when no camera is registered for the source — the detection
  /// is still a detection, just unattributed.
  final VisionCameraInfo? camera;

  /// Camera forward azimuth, clockwise from north, stamped at
  /// ingest from the registered camera (or from the feed, when it
  /// knows the heading). Null when unknown — bearings are then
  /// relative to the camera's forward axis, never claimed compass.
  final double? cameraHeadingDeg;

  bool get hasRange => rangeMm != null;
  bool get isPerson => cocoClass.trim().toLowerCase() == visionWithheldClass;

  VisionDetection copyWith({
    VisionDirection? direction,
    double? bearingDeg,
    int? rangeMm,
    String? model,
    bool? simulated,
    VisionCameraInfo? camera,
    double? cameraHeadingDeg,
  }) =>
      VisionDetection(
        cocoClass: cocoClass,
        confidence: confidence,
        bbox: bbox,
        bearingDeg: bearingDeg ?? this.bearingDeg,
        bearingIsCompass: bearingIsCompass,
        direction: direction ?? this.direction,
        rangeMm: rangeMm ?? this.rangeMm,
        source: source,
        timestamp: timestamp,
        trackId: trackId,
        model: model ?? this.model,
        simulated: simulated ?? this.simulated,
        camera: camera ?? this.camera,
        cameraHeadingDeg: cameraHeadingDeg ?? this.cameraHeadingDeg,
      );

  Map<String, Object?> toJson() => {
        'class': cocoClass,
        'confidence': confidence,
        if (bbox != null) 'bbox': bbox!.toJson(),
        if (bearingDeg != null) 'bearing_deg': bearingDeg,
        if (bearingDeg != null) 'bearing_is_compass': bearingIsCompass,
        'direction': direction.name,
        if (rangeMm != null) 'range_mm': rangeMm,
        'source': source,
        if (model != null) 'model': model,
        if (simulated) 'simulated': true,
        if (cameraHeadingDeg != null) 'camera_heading_deg': cameraHeadingDeg,
      };

  /// The eight fleet-hop fields (vision branch review fix
  /// 21ceb2f, S2): `visionLabel` / `visionBbox` / `visionSpatial` /
  /// `visionModel` / `visionTrackId` / `visionSimulated` /
  /// `visionCamera` / `visionCameraHeadingDeg`. Every key is always
  /// present — null when the feed never supplied that value, never
  /// a guessed one — so a peer re-sharing this sighting arrives
  /// with its label, box, model, camera and heading intact instead
  /// of label-less. `visionSpatial` is null on this path: the OAK
  /// bridge UDP datagrams carry bearing + range, not a 3D spatial
  /// position, and a spatial coordinate is never synthesised from
  /// them (the y component is unmeasured). The fleet hop must use
  /// `bearing_deg` + `range_mm` for geometry on this path.
  /// The copy site in fleet_service.dart (NOT this file) must copy
  /// all eight keys into the prefixed peer observation.
  Map<String, Object?> fleetFields() => {
        'visionLabel': cocoClass,
        'visionBbox': bbox == null
            ? null
            : [bbox!.xmin, bbox!.ymin, bbox!.xmax, bbox!.ymax],
        'visionSpatial': null,
        'visionModel': model,
        'visionTrackId': trackId,
        'visionSimulated': simulated,
        'visionCamera': camera?.toJson(),
        'visionCameraHeadingDeg': cameraHeadingDeg,
      };

  @override
  String toString() =>
      'VisionDetection($cocoClass ${(confidence * 100).round()}% '
      'bearing=${bearingDeg?.toStringAsFixed(1)} '
      'range=${rangeMm == null ? 'none' : '${rangeMm}mm'} '
      'dir=${direction.name})';
}

/// Bearing from a normalised box-centre x + horizontal FOV, relative
/// to the camera's forward axis (0 = straight ahead, negative =
/// left). Linear in the offset — good to ~a degree for the narrow
/// angles a distant target occupies. Mirrors oak_bridge.py
/// `bearing_from_box` without the heading rotation.
double bearingFromBoxCentre(double cxNorm, double hfovDeg) =>
    (cxNorm - 0.5) * hfovDeg;

/// Normalise a compass bearing to [0, 360).
double normaliseBearing(double deg) {
  var b = deg % 360.0;
  if (b < 0) b += 360.0;
  return b;
}

/// Compass bearing from a box centre + the compass heading the
/// camera faces. Mirrors oak_bridge.py `bearing_from_box`.
double compassBearingFromBox(
        double cxNorm, double hfovDeg, double headingDeg) =>
    normaliseBearing(headingDeg + bearingFromBoxCentre(cxNorm, hfovDeg));

/// 16-point compass name for a bearing, e.g. 12.3 → "NNE".
String compassPoint(double bearingDeg) {
  const points = [
    'N', 'NNE', 'NE', 'ENE', 'E', 'ESE', 'SE', 'SSE',
    'S', 'SSW', 'SW', 'WSW', 'W', 'WNW', 'NW', 'NNW',
  ];
  final idx =
      ((normaliseBearing(bearingDeg) + 11.25) / 22.5).floor() % 16;
  return points[idx];
}

/// Bearing from DepthAI spatial coordinates (x right, z forward, mm)
/// + camera heading. Mirrors oak_bridge.py `bearing_from_spatial`.
double bearingFromSpatial(double xMm, double zMm, double headingDeg) =>
    normaliseBearing(
        math.atan2(xMm, zMm) * 180.0 / math.pi + headingDeg);

/// True when the stereo depth is inside the trusted window.
/// Mirrors oak_bridge.py `depth_is_valid`.
bool depthIsValid(int zMm, {int minMm = visionDepthMinMm, int maxMm = visionDepthMaxMm}) =>
    zMm >= minMm && zMm <= maxMm;

// ---------------------------------------------------------------------------
// Cameras — identity, announce freshness, detector health.
//
// Ported from the vision branch (feature/chat-harness-vision,
// commits 21ceb2f / 61c2f78 / 1f7d837): the bridge announces its
// camera on start (`sensor_announce`, kind `camera`) and the
// service keeps one [VisionCameraState] per sensor id. Freshness
// is the liveness signal — a camera that stops announcing is
// gone quiet, not "watching".
// ---------------------------------------------------------------------------

/// Staleness horizon for a camera announce: 60 s (the bridge
/// re-announces on a ~30 s cadence, like VOXL — same horizon as
/// [visionDetectionStaleAfter], so the connected/quiet boundary
/// agrees everywhere).
const Duration visionCameraStaleAfter = Duration(seconds: 60);

/// What the bridge knows about one camera source — identity +
/// capabilities only, no secrets, no paths, no frames. This is
/// what the app recognizes ("plug a camera in, hit the button")
/// and what the harness talks about when Jeremy asks about the
/// camera. Anything the bridge could not learn is null, never
/// guessed.
class VisionCameraInfo {
  const VisionCameraInfo({
    required this.kind,
    required this.name,
    this.hasDepth = false,
    this.hasOnboardAi = false,
    this.hfovDeg,
    this.resolution,
    this.deviceId,
    this.notes,
    this.streamUrl,
  });

  /// 'oak' (DepthAI device), 'uvc' (OpenCV UVC camera),
  /// 'eud' (Android phone camera sensor), 'mock'.
  final String kind;

  /// Human name, e.g. 'Luxonis OAK-D Pro' or 'USB 2.0 Camera'.
  final String name;

  /// True when the source reports stereo depth (OAK only).
  final bool hasDepth;

  /// True when detection runs on the camera (OAK VPU / Hailo
  /// NPU); false means the host runs the detector (UVC path).
  final bool hasOnboardAi;

  /// Horizontal field of view in degrees, when known.
  final double? hfovDeg;

  /// Capture resolution (width, height) when known.
  final (int, int)? resolution;

  /// OpenCV index (UVC) or DepthAI device id (OAK), when known.
  final String? deviceId;

  /// Extra honest notes, e.g. how the camera was found.
  final String? notes;

  /// MJPEG stream URL when the source serves one (EUD camera).
  /// Parsed leniently here; the EUD feed applies its own
  /// strict shape check before a tile fetches it.
  final String? streamUrl;

  /// One-line spoken form: "Luxonis OAK-D Pro (DepthAI, onboard
  /// AI, stereo depth)" / "USB 2.0 Camera (UVC, host detection)".
  String get spoken {
    final buf = StringBuffer(name);
    buf.write(kind == 'oak'
        ? ' (DepthAI'
        : kind == 'uvc'
            ? ' (UVC'
            : kind == 'eud'
                ? ' (EUD phone camera'
                : ' ($kind');
    buf.write(hasOnboardAi ? ', onboard AI' : ', host detection');
    if (hasDepth) buf.write(', stereo depth');
    buf.write(')');
    return buf.toString();
  }

  Map<String, Object?> toJson() => {
        'kind': kind,
        'name': name,
        'has_depth': hasDepth,
        'has_onboard_ai': hasOnboardAi,
        if (hfovDeg != null) 'hfov_deg': hfovDeg,
        if (resolution != null)
          'resolution': [resolution!.$1, resolution!.$2],
        if (deviceId != null) 'device_id': deviceId,
        if (notes != null) 'notes': notes,
        if (streamUrl != null) 'stream_url': streamUrl,
      };
}

/// One registered camera: the last announce from a sensor id,
/// with the detector health the bridge reported on it.
///
/// A person in frame never announces the camera (person
/// detections never leave the bridge), so registering a camera
/// can never leak a person-class sighting.
class VisionCameraState {
  const VisionCameraState({
    required this.sensorId,
    required this.camera,
    this.headingDeg,
    this.detectorStatus,
    this.detectorErrors = 0,
    required this.lastAnnounceAt,
  });

  final String sensorId;

  /// Camera identity + capabilities (see [VisionCameraInfo]).
  final VisionCameraInfo camera;

  /// Camera forward azimuth, clockwise from north, when known.
  final double? headingDeg;

  /// Detector health the bridge reports on its announce:
  /// 'ok' while ticks succeed, 'failing' after 3 consecutive
  /// tick failures (see vision_bridge.py DETECTOR_FAILING_AFTER).
  /// Null when the announce carries no health field (an older
  /// bridge) — unknown, not ok.
  final String? detectorStatus;

  /// Total tick errors the bridge has counted this run (0 when
  /// the announce carries no health field).
  final int detectorErrors;

  /// Wall-clock time the announce arrived.
  final DateTime lastAnnounceAt;

  bool get isFailing => detectorStatus == 'failing';

  bool isStaleAt(DateTime now) =>
      now.difference(lastAnnounceAt) > visionCameraStaleAfter;

  bool get isStale => isStaleAt(DateTime.now());

  bool isFreshAt(DateTime now) => !isStaleAt(now);
}

/// Parse one `sensor_announce` camera registration datagram.
/// Never throws; returns null for anything that is not a
/// well-formed camera announce.
///
///   {"type":"sensor_announce","kind":"camera","sensor":"oak-pro-1",
///    "camera":{"kind":"oak","name":"Luxonis OAK-D Pro",
///    "has_depth":true,"has_onboard_ai":true,"hfov_deg":69.0},
///    "heading_deg":137.0,
///    "detector":{"status":"ok","tick_errors":0},"t":..}
///
/// The `detector` object is the bridge's detector health:
/// 'ok' / 'failing' + total tick errors. Absent on announces
/// from older bridges — that reads as unknown health, never ok.
/// Other `kind` values are ignored (the VOXL announce parses
/// the same way). Ported from the vision branch's
/// `SensorProtocol.parseCameraAnnounceJson`.
VisionCameraState? parseVisionCameraAnnounceJson(
    Map<String, dynamic> j,
    {DateTime? receivedAt}) {
  final now = receivedAt ?? DateTime.now();
  try {
    if ('${j['type']}' != 'sensor_announce') return null;
    if ('${j['kind'] ?? ''}'.toLowerCase() != 'camera') return null;
    final id = '${j['sensor'] ?? ''}'.trim();
    if (id.isEmpty) return null;
    final camera = _parseVisionCamera(j['camera']);
    if (camera == null) return null;
    final heading = j['heading_deg'];
    // Detector health: a {"status","tick_errors"} map. Lenient —
    // an unknown status string or a non-numeric error count reads
    // as unknown/0, never a parse failure (the announce still
    // registers the camera).
    String? detectorStatus;
    var detectorErrors = 0;
    final detector = j['detector'];
    if (detector is Map) {
      final rawStatus = detector['status'];
      if (rawStatus is String) {
        final s = rawStatus.trim().toLowerCase();
        if (s == 'ok' || s == 'failing') detectorStatus = s;
      }
      final rawErrors = detector['tick_errors'];
      if (rawErrors is num && rawErrors.isFinite && rawErrors >= 0) {
        detectorErrors = rawErrors.toInt();
      }
    }
    final ts = j['t'];
    final announceAt = ts is num
        ? DateTime.fromMillisecondsSinceEpoch((ts.toDouble() * 1000).round())
        : now;
    return VisionCameraState(
      sensorId: id,
      camera: camera,
      headingDeg: heading is num && heading.isFinite
          ? heading.toDouble() % 360
          : null,
      detectorStatus: detectorStatus,
      detectorErrors: detectorErrors,
      lastAnnounceAt: announceAt,
    );
  } catch (_) {
    return null;
  }
}

/// Parse the small `camera` object on a VISION datagram or a
/// camera announce. Lenient: a malformed camera map yields null,
/// but a map with no usable kind/name is not a camera at all.
VisionCameraInfo? _parseVisionCamera(dynamic raw) {
  if (raw is! Map) return null;
  final kind = raw['kind'];
  final name = raw['name'];
  if (kind is! String || kind.trim().isEmpty) return null;
  if (name is! String || name.trim().isEmpty) return null;
  double? hfov;
  final rawHfov = raw['hfov_deg'];
  if (rawHfov is num && rawHfov.isFinite && rawHfov > 0) {
    hfov = rawHfov.toDouble();
  }
  (int, int)? resolution;
  final rawRes = raw['resolution'];
  if (rawRes is List && rawRes.length == 2) {
    final w = rawRes[0];
    final h = rawRes[1];
    if (w is num && h is num && w > 0 && h > 0) {
      resolution = (w.toInt(), h.toInt());
    }
  }
  bool asBool(dynamic v, bool fallback) => v is bool ? v : fallback;
  final deviceId = raw['device_id'];
  final notes = raw['notes'];
  final streamUrl = raw['stream_url'];
  return VisionCameraInfo(
    kind: kind.trim().toLowerCase(),
    name: name.trim(),
    hasDepth: asBool(raw['has_depth'], false),
    hasOnboardAi: asBool(raw['has_onboard_ai'], false),
    hfovDeg: hfov,
    resolution: resolution,
    deviceId: deviceId is String && deviceId.isNotEmpty ? deviceId : null,
    notes: notes is String && notes.isNotEmpty ? notes : null,
    streamUrl:
        streamUrl is String && streamUrl.isNotEmpty ? streamUrl : null,
  );
}

/// The vision entry of the integrations inventory, as the
/// service computes it — status + detail only. The app surface
/// ([AppStateChatSurface.integrations]) wraps it in a
/// [ChatIntegration]; this type lives here so the decision logic
/// stays testable without the harness core (which imports this
/// file — a [ChatIntegration] here would be a circular import).
class VisionIntegrationSummary {
  const VisionIntegrationSummary({
    required this.id,
    required this.label,
    required this.status,
    required this.detail,
  });

  /// `vision:<sensorId>` — the sensor the entry speaks for.
  final String id;

  /// 'Vision camera' + the first camera's name when known.
  final String label;

  /// 'live' | 'error' | 'configured'. 'configured' is the honest
  /// "not live" — a camera that stopped announcing is gone quiet,
  /// not live, and never reads as an error on its own.
  final String status;

  /// What the entry says: 'N in view', 'detector failing — N
  /// tick errors', 'no sightings yet', 'no sightings recently',
  /// or 'camera gone quiet — last announce Xm ago …'. The
  /// gone-quiet form always names WHEN it went quiet (the age of
  /// the last announce), never just a boolean.
  final String detail;
}

/// Short human age: 45 s → '45s ago', 3 min → '3m ago',
/// 2 h → '2h ago'. Used for "since when" in gone-quiet detail.
String visionAgeString(Duration age) {
  if (age < const Duration(seconds: 60)) {
    return '${age.inSeconds}s ago';
  }
  if (age < const Duration(hours: 1)) return '${age.inMinutes}m ago';
  return '${age.inHours}h ago';
}

// ---------------------------------------------------------------------------
// Person boundary (hard). This is the ONLY place a person-class
// detection may be seen — everything downstream receives the filtered
// list, so a person can never leak into a snapshot, a narration, a
// log, or storage through this layer.
// ---------------------------------------------------------------------------

/// Drop every `person`-class detection. Case-insensitive; the class
/// string is matched trimmed and lower-cased, so "Person",
/// " PERSON " and "person" are all withheld.
List<VisionDetection> filterPersonDetections(
    List<VisionDetection> detections) =>
        detections.where((d) => !d.isPerson).toList();

/// True when the input list contained at least one person-class
/// detection (used to report "motion detected (class withheld)"
/// without ever naming the class downstream).
bool containsWithheldDetection(List<VisionDetection> detections) =>
    detections.any((d) => d.isPerson);

// ---------------------------------------------------------------------------
// Direction from bbox movement across frames.
// ---------------------------------------------------------------------------

/// Tracks one object across frames and derives inbound/outbound
/// from bbox-area change: a growing box is approaching, a shrinking
/// box is receding. A box sliding sideways with no area change is
/// lateral. Needs at least two frames; before that, `unknown`.
class VisionMotionTracker {
  VisionMotionTracker({this.minFrames = 2});

  final int minFrames;
  final Map<String, _Track> _tracks = {};

  /// Update with the latest detections; returns the same detections
  /// with [VisionDetection.direction] filled in from track history.
  List<VisionDetection> update(List<VisionDetection> detections) {
    final now = DateTime.now();
    final out = <VisionDetection>[];
    final seen = <String>{};
    for (final d in detections) {
      final key = _trackKey(d);
      seen.add(key);
      final prev = _tracks[key];
      if (prev == null || prev.frames < minFrames - 1) {
        _tracks[key] = _Track(
          area: d.bbox?.area,
          cx: d.bbox?.cx,
          frames: (prev?.frames ?? 0) + 1,
          lastSeen: now,
        );
        // First frame: no history to derive a direction from, so a
        // direction the feed already set is kept, never overwritten
        // with a guess. Unset stays unknown.
        out.add(d);
        continue;
      }
      var direction = _direction(prev, d);
      if (direction == VisionDirection.unknown &&
          d.direction != VisionDirection.unknown) {
        // No bbox data to derive from (the OAK path carries no
        // box): keep a direction the feed already set instead of
        // overwriting it with unknown on frame ≥ 2.
        direction = d.direction;
      }
      _tracks[key] = _Track(
        area: d.bbox?.area,
        cx: d.bbox?.cx,
        frames: prev.frames + 1,
        lastSeen: now,
      );
      out.add(d.copyWith(direction: direction));
    }
    _tracks.removeWhere((k, t) =>
        !seen.contains(k) &&
        now.difference(t.lastSeen) > visionDetectionStaleAfter);
    return out;
  }

  String _trackKey(VisionDetection d) =>
      d.trackId != null ? 't${d.trackId}' : '${d.source}:${d.cocoClass}';

  VisionDirection _direction(_Track prev, VisionDetection d) {
    final prevArea = prev.area;
    final area = d.bbox?.area;
    if (prevArea != null && area != null && prevArea > 0 && area > 0) {
      final ratio = area / prevArea;
      if (ratio >= 1.15) return VisionDirection.inbound;
      if (ratio <= 0.87) return VisionDirection.outbound;
    }
    final prevCx = prev.cx;
    final cx = d.bbox?.cx;
    if (prevCx != null && cx != null && (cx - prevCx).abs() >= 0.05) {
      return VisionDirection.lateral;
    }
    return VisionDirection.unknown;
  }

  void clear() => _tracks.clear();
}

class _Track {
  _Track({this.area, this.cx, required this.frames, required this.lastSeen});
  final double? area;
  final double? cx;
  final int frames;
  final DateTime lastSeen;
}

// ---------------------------------------------------------------------------
// Detector seam — RF-DETR config + interface. NO on-device RF-DETR
// runtime is verified for Flutter (see module doc); the seam exists
// so a real runtime can land behind it without touching callers.
// ---------------------------------------------------------------------------

/// RF-DETR model variant. Nano: 30.5M params, 384×384, 48.4 COCO AP,
/// ~2.3 ms on T4 TensorRT FP16. Small: 32.1M params, 512×512, 53.0 AP.
/// Mobile TFLite export is experimental/WIP per Roboflow docs;
/// ExecuTorch/XNNPACK ~80 ms on an ARM CPU edge proxy. Phone
/// GPU-delegate/NNAPI speed UNVERIFIED.
enum RfDetrVariant { nano, small }

class RfDetrConfig {
  const RfDetrConfig({
    this.variant = RfDetrVariant.nano,
    this.confidenceThreshold = 0.5,
    this.modelPath,
  });

  factory RfDetrConfig.nano({double confidenceThreshold = 0.5, String? modelPath}) =>
      RfDetrConfig(
        variant: RfDetrVariant.nano,
        confidenceThreshold: confidenceThreshold,
        modelPath: modelPath,
      );

  factory RfDetrConfig.small({double confidenceThreshold = 0.5, String? modelPath}) =>
      RfDetrConfig(
        variant: RfDetrVariant.small,
        confidenceThreshold: confidenceThreshold,
        modelPath: modelPath,
      );

  final RfDetrVariant variant;
  final double confidenceThreshold;

  /// On-device model file, when a runtime exists. Null today —
  /// there is no verified in-app RF-DETR runtime; see module doc.
  final String? modelPath;

  int get inputSize => variant == RfDetrVariant.nano ? 384 : 512;

  Map<String, Object?> toJson() => {
        'variant': variant.name,
        'input_size': inputSize,
        'confidence_threshold': confidenceThreshold,
        if (modelPath != null) 'model_path': modelPath,
      };
}

/// One frame handed to a detector. `bytes` is the raw frame payload
/// in the detector's expected layout (RGB, [width]x[height]); null
/// when the source only yields detections, not pixels (the OAK
/// bridge path — the model runs on the camera, not in-app).
class VisionFrame {
  VisionFrame({
    required this.width,
    required this.height,
    this.bytes,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.fromMillisecondsSinceEpoch(0);

  final int width;
  final int height;
  final List<int>? bytes;
  final DateTime timestamp;
}

/// Detector seam. A real RF-DETR runtime implements [detect]; until
/// one exists, [UnavailableDetector] answers honestly.
abstract class VisionDetector {
  RfDetrConfig get config;
  bool get available;
  String get statusLine;
  Future<List<VisionDetection>> detect(VisionFrame frame);
}

/// Honest fallback: no on-device detector is available in this
/// build. `detect` returns no detections and never throws; the
/// status line says so plainly.
class UnavailableDetector implements VisionDetector {
  UnavailableDetector({this.config = const RfDetrConfig()});

  @override
  final RfDetrConfig config;

  @override
  bool get available => false;

  @override
  String get statusLine =>
      'No on-device detector — no verified RF-DETR runtime for '
      'Flutter in this build. Vision comes from the OAK bridge feed '
      'when connected.';

  @override
  Future<List<VisionDetection>> detect(VisionFrame frame) async => const [];
}

// ---------------------------------------------------------------------------
// Feeds
// ---------------------------------------------------------------------------

/// A source of vision detections: the OAK bridge feed, a generic
/// UVC camera feed, or the phone camera feed. Feeds emit detections
/// (already person-filtered by the service — see [VisionService]);
/// a feed that cannot run degrades to `available == false` with an
/// honest [statusLine], never a crash.
abstract class VisionFeed {
  String get feedId;
  String get label;
  bool get available;
  String get statusLine;
  Stream<VisionDetection> get detections;
  Future<void> start();
  Future<void> stop();

  /// Camera announces this feed makes (the bridge's
  /// `sensor_announce` datagrams; a UVC feed announces each
  /// discovered camera). Default: no announces. The owning
  /// [VisionService] subscribes in [VisionService.attachFeed]
  /// and registers every announce in its camera registry.
  Stream<VisionCameraState> get cameraAnnounces => const Stream.empty();

  /// Release feed resources (close streams, release sockets).
  /// Default no-op; feeds that hold resources override it. The
  /// owning [VisionService] calls this from its own dispose.
  void dispose() {}
}

/// A feed that is not connected / not available. `start` is a no-op;
/// `detections` never emits.
class UnavailableFeed implements VisionFeed {
  UnavailableFeed({required this.feedId, required this.label, required this.reason});

  @override
  final String feedId;
  @override
  final String label;
  final String reason;

  @override
  bool get available => false;

  @override
  String get statusLine => reason;

  @override
  Stream<VisionDetection> get detections => const Stream.empty();

  @override
  Stream<VisionCameraState> get cameraAnnounces => const Stream.empty();

  @override
  Future<void> start() async {}

  @override
  void dispose() {}

  @override
  Future<void> stop() async {}
}

// ---------------------------------------------------------------------------
// Motion gating — detections are only evaluated when motion fires,
// not every frame. A motion-triggered (not every-frame) design is
// what makes ~10–12 FPS on-device detection realistic.
// ---------------------------------------------------------------------------

/// Motion-gated detection: [arm] on a motion event, [evaluate]
/// runs the detector only while armed (inside [window] of the last
/// motion event). Outside the window it returns no detections
/// without calling the detector at all.
class VisionMotionTrigger {
  VisionMotionTrigger({
    required this.detector,
    this.window = const Duration(seconds: 5),
    this.cooldown = const Duration(milliseconds: 500),
  });

  final VisionDetector detector;
  final Duration window;
  final Duration cooldown;

  DateTime? _lastMotion;
  DateTime? _lastEvaluate;

  bool get isArmed {
    final m = _lastMotion;
    if (m == null) return false;
    return DateTime.now().difference(m) <= window;
  }

  void arm({DateTime? at}) {
    _lastMotion = at ?? DateTime.now();
  }

  Future<List<VisionDetection>> evaluate(VisionFrame frame) async {
    if (!isArmed) return const [];
    final last = _lastEvaluate;
    if (last != null &&
        DateTime.now().difference(last) < cooldown) {
      return const [];
    }
    _lastEvaluate = DateTime.now();
    return detector.detect(frame);
  }
}

// ---------------------------------------------------------------------------
// Narration — what the talker says about the latest detections.
// Object class + direction only. Person-class detections never reach
// here (filtered upstream); if the ONLY motion was a withheld class,
// [describeLatest] is called with [motionOnlyWithheld] true and
// answers "motion detected (class withheld)" — no class, no box,
// no identity.
// ---------------------------------------------------------------------------

class VisionNarrator {
  /// One or two plain sentences for "what do you see".
  /// `detections` must already be person-filtered.
  static String describeLatest(
    List<VisionDetection> detections, {
    bool motionOnlyWithheld = false,
  }) {
    if (detections.isEmpty) {
      if (motionOnlyWithheld) {
        return 'Motion detected (class withheld).';
      }
      return 'Nothing in view right now.';
    }
    final parts = detections.take(3).map((d) {
      final dir = switch (d.direction) {
        VisionDirection.inbound => 'coming in',
        VisionDirection.outbound => 'moving away',
        VisionDirection.lateral => 'moving across',
        VisionDirection.unknown => '',
      };
      final bearing = d.bearingDeg == null
          ? ''
          : d.bearingIsCompass
              ? ' to the ${compassPoint(d.bearingDeg!)}'
              : ' ${d.bearingDeg! >= 0 ? 'right' : 'left'} '
                  '${d.bearingDeg!.abs().toStringAsFixed(0)}°';
      // NO distance, ever — Jeremy's frozen rule (Dec 9, 2026):
      // vision identifies WHAT it is and the DIRECTION it is
      // coming from, never how far away. A detection may still
      // carry rangeMm as data (OAK stereo depth, when valid —
      // see the snapshot), but the talker never speaks it.
      final dirBit = dir.isEmpty ? '' : ', $dir';
      return '${d.cocoClass}$bearing$dirBit';
    }).join('; ');
    final extra = detections.length > 3
        ? ' (and ${detections.length - 3} more)'
        : '';
    return 'I can see: $parts$extra.';
  }
}

// ---------------------------------------------------------------------------
// VisionService — the harness's single vision entry point. Holds the
// feeds, applies the person filter exactly once at ingest, tracks
// direction across frames, and keeps the latest snapshot the talker
// narrates. Vision never touches the tripwire.
// ---------------------------------------------------------------------------

class VisionService {
  VisionService({VisionMotionTracker? tracker}) : _tracker = tracker ?? VisionMotionTracker();

  final VisionMotionTracker _tracker;
  final List<VisionFeed> _feeds = [];
  final List<VisionDetection> _latest = [];
  final List<StreamSubscription<dynamic>> _subs = [];
  final Map<VisionFeed, List<StreamSubscription<dynamic>>> _feedSubs = {};
  final Map<String, VisionCameraState> _cameras = {};
  bool _withheldMotionSeen = false;
  DateTime? _withheldMotionAt;
  bool _everConnected = false;
  bool _everSeenDetections = false;

  List<VisionFeed> get feeds => List.unmodifiable(_feeds);

  /// Registered cameras, by sensor id (last announce wins).
  /// Includes stale cameras — use [VisionService.visionConnected]
  /// or [VisionCameraState.isStaleAt] to tell live from quiet.
  Map<String, VisionCameraState> get cameras =>
      Map.unmodifiable(_cameras);

  /// True when a camera feed is LIVE right now: a camera announce
  /// arrived within the 60 s horizon, or a sighting arrived
  /// recently (detections are pruned at 60 s). A dead bridge
  /// reads false here — a feed that stops announcing is gone
  /// quiet, not "watching". See [visionEverConnected] to tell
  /// "never connected" from "went quiet". Freshness-gated, never
  /// latched (vision branch review fix 21ceb2f, S1).
  bool visionConnected({DateTime? now}) {
    final at = now ?? DateTime.now();
    if (_cameras.values.any((c) => c.isFreshAt(at))) return true;
    final cutoff = at.subtract(visionDetectionStaleAfter);
    return _latest.any((d) => !d.timestamp.isBefore(cutoff));
  }

  /// True once any camera has ever announced or any detection
  /// (even a withheld person-class one — the camera was live)
  /// has been ingested this session. Latches; only
  /// [visionConnected] is freshness-gated.
  bool get visionEverConnected => _everConnected;

  /// Register (or refresh) a camera announce. Keeps the newest
  /// announce per sensor id; an older re-delivered announce never
  /// moves the freshness clock backwards.
  void noteCameraAnnounce(VisionCameraState state) {
    final prev = _cameras[state.sensorId];
    if (prev != null &&
        !state.lastAnnounceAt.isAfter(prev.lastAnnounceAt)) {
      return;
    }
    _cameras[state.sensorId] = state;
    _everConnected = true;
  }

  @visibleForTesting
  void noteCameraAnnounceForTest(VisionCameraState state) =>
      noteCameraAnnounce(state);

  /// 'live' when sightings from this camera arrived recently,
  /// 'connected' when announced but nothing in view yet,
  /// 'standby' when the announce is stale (60 s horizon),
  /// 'error' when the bridge reports its detector failing and
  /// nothing is in view (a dead detector is not "nothing in
  /// view"). A stale announce reads 'standby' even when the
  /// last-known health was failing: the bridge is gone, not
  /// just its detector. Ported from the vision branch's
  /// `_cameraStatusFor` (61c2f78, S3).
  String cameraStatusFor(String sensorId, {DateTime? now}) {
    final at = now ?? DateTime.now();
    final a = _cameras[sensorId];
    if (a == null) return 'standby';
    if (a.isStaleAt(at)) return 'standby';
    final seen = latestDetectionsAt(at).where((d) => d.source == sensorId);
    if (seen.isNotEmpty) return 'live';
    if (a.isFailing) return 'error';
    return 'connected';
  }

  /// One-line detail for the camera answer: how many in view, or
  /// nothing in view — or the detector failure when the bridge
  /// reports one and the announce is fresh. A STALE announce
  /// reads 'gone quiet — last announce <age>', never 'nothing in
  /// view': an empty view and a dead bridge are different facts.
  /// Ported from the vision branch's `_cameraDetailFor`
  /// (61c2f78, S3).
  String cameraDetailFor(String sensorId, {DateTime? now}) {
    final at = now ?? DateTime.now();
    final a = _cameras[sensorId];
    final inView = latestDetectionsAt(at)
        .where((d) => d.source == sensorId)
        .length;
    if (inView > 0) return '$inView in view';
    if (a != null && a.isFreshAt(at) && a.isFailing) {
      final n = a.detectorErrors;
      return n > 0 ? 'detector failing — $n tick errors'
          : 'detector failing';
    }
    if (a != null && a.isStaleAt(at)) {
      return 'gone quiet — last announce '
          '${visionAgeString(at.difference(a.lastAnnounceAt))}';
    }
    return 'nothing in view';
  }

  /// The vision entry for the integrations inventory, or null
  /// when no camera has ever announced and nothing was ever seen
  /// (there is no vision integration to list yet). Ported from
  /// the vision branch's `integrations()` vision entry
  /// (61c2f78 S1 + 1f7d837 N2), with the gone-quiet "since when":
  /// the detail always carries the age of the last announce.
  ///
  /// Status: 'live' when detections are in view; 'error' when a
  /// FRESH camera's detector is failing (checks EVERY fresh
  /// camera, not just the first — a second failing camera must
  /// not hide behind a healthy first one); 'configured' otherwise
  /// (the honest "not live"). Detail distinguishes never-seen
  /// (fresh announce, never seen), no-sightings-recently (seen
  /// before, none recent), and gone quiet (announce stale — with
  /// the last-announce age, and whether sightings were ever seen).
  VisionIntegrationSummary? visionIntegrationSummary({DateTime? now}) {
    final at = now ?? DateTime.now();
    if (!_everConnected) return null;
    final latest = latestDetectionsAt(at);
    final firstCam = _cameras.values.firstOrNull;
    final camName = firstCam?.camera.name;
    final anyFresh = _cameras.values.any((a) => a.isFreshAt(at));
    // Check EVERY fresh camera, not just the first (N2): a
    // second fresh camera whose detector is failing must not
    // hide behind a healthy first camera.
    final freshFailing = _cameras.values
        .where((a) => a.isFreshAt(at) && a.isFailing)
        .toList();
    String status;
    String detail;
    if (latest.isNotEmpty) {
      status = 'live';
      detail = '${latest.length} in view';
    } else if (freshFailing.isNotEmpty) {
      status = 'error';
      final worst = freshFailing.reduce((a, b) =>
          a.detectorErrors >= b.detectorErrors ? a : b);
      final n = worst.detectorErrors;
      detail = n > 0
          ? 'detector failing — $n tick errors'
          : 'detector failing';
      if (freshFailing.length > 1) {
        final names = freshFailing.map((a) => a.camera.name).join(', ');
        detail += ' (${freshFailing.length} cameras failing: $names)';
      }
    } else if (anyFresh) {
      status = 'configured';
      detail = _everSeenDetections
          ? 'no sightings recently'
          : 'no sightings yet';
    } else if (_cameras.isEmpty) {
      // Sightings once arrived with no camera info, and none
      // recently — no camera to call quiet.
      status = 'configured';
      detail = 'no sightings recently';
    } else {
      // Gone quiet: the detail says since when (age of the most
      // recent announce) and whether sightings were ever seen.
      status = 'configured';
      final lastAnnounce = _cameras.values
          .map((a) => a.lastAnnounceAt)
          .reduce((a, b) => a.isAfter(b) ? a : b);
      final age = visionAgeString(at.difference(lastAnnounce));
      detail = _everSeenDetections
          ? 'camera gone quiet — last announce $age, sightings seen before'
          : 'camera gone quiet — last announce $age, no sightings yet';
    }
    return VisionIntegrationSummary(
      // Stable id: always the first camera's sensorId, never the
      // detection source — the id must not flip when a sighting
      // comes in view or leaves it (UI key churn).
      id: 'vision:${firstCam?.sensorId ?? 'camera'}',
      label: 'Vision camera'
          '${camName == null ? '' : ' ($camName)'}',
      status: status,
      detail: detail,
    );
  }

  /// Latest person-filtered detections, freshest first, within the
  /// staleness window, as of [at] (now when omitted). Never
  /// contains a person-class detection.
  List<VisionDetection> latestDetectionsAt(DateTime at) {
    final cutoff = at.subtract(visionDetectionStaleAfter);
    _latest.removeWhere((d) => d.timestamp.isBefore(cutoff));
    return List.unmodifiable(_latest);
  }

  /// Latest person-filtered detections, freshest first, within the
  /// staleness window. Never contains a person-class detection.
  List<VisionDetection> get latestDetections =>
      latestDetectionsAt(DateTime.now());

  /// True when the only recent motion was a withheld (person-class)
  /// detection — reported as motion, never as a class.
  bool get hasWithheldMotionOnly {
    if (latestDetections.isNotEmpty) return false;
    final at = _withheldMotionAt;
    if (at == null) return false;
    return DateTime.now().difference(at) <= visionDetectionStaleAfter;
  }

  bool get hasAnyFeed => _feeds.any((f) => f.available);
  bool get hasDetections => latestDetections.isNotEmpty;

  void attachFeed(VisionFeed feed) {
    if (_feeds.any((f) => f.feedId == feed.feedId)) return;
    _feeds.add(feed);
    final subs = <StreamSubscription<dynamic>>[
      feed.detections.listen(_ingest),
      feed.cameraAnnounces.listen(noteCameraAnnounce),
    ];
    _feedSubs[feed] = subs;
    _subs.addAll(subs);
  }

  /// Detach one feed (camera unplugged): cancel its subscriptions,
  /// drop its camera-registry entry so it stops reading connected,
  /// and dispose it. Other feeds are untouched.
  Future<void> detachFeed(VisionFeed feed) async {
    if (!_feeds.remove(feed)) return;
    final subs = _feedSubs.remove(feed) ?? const [];
    for (final sub in subs) {
      _subs.remove(sub);
      await sub.cancel();
    }
    _cameras.remove(feed.feedId);
    _latest.removeWhere((d) => d.source == feed.feedId);
    await feed.stop();
    feed.dispose();
  }

  /// Ingest one raw detection. The person filter runs HERE, before
  /// storage, narration, or the snapshot — a person-class detection
  /// is never stored. Test seam is [ingestForTest].
  ///
  /// A detection is stamped with its camera's identity + heading
  /// from the registry when the source sensor id matches a
  /// registered camera (the feed's own values win when the
  /// detection already carries them). A person-class detection
  /// still latches [visionEverConnected] — the camera was live —
  /// but is never stored, so it can never reach a snapshot, a
  /// narration, or the fleet fields.
  void _ingest(VisionDetection detection) {
    _everConnected = true;
    if (detection.isPerson) {
      _withheldMotionSeen = true;
      _withheldMotionAt = DateTime.now();
      return;
    }
    _everSeenDetections = true;
    final cam = _cameras[detection.source];
    final stamped = cam == null
        ? detection
        : detection.copyWith(
            camera: detection.camera ?? cam.camera,
            cameraHeadingDeg:
                detection.cameraHeadingDeg ?? cam.headingDeg,
          );
    final tracked = _tracker.update([stamped]);
    _latest
      ..removeWhere((d) =>
          (d.trackId != null &&
                  d.trackId == detection.trackId &&
                  d.source == detection.source) ||
              // No track id (the OAK path never carries one):
              // dedup by source + class, or repeated detections
              // of the same class accumulate and the narrator
              // repeats "airplane; airplane; airplane".
              (d.trackId == null &&
                  detection.trackId == null &&
                  d.source == detection.source &&
                  d.cocoClass == detection.cocoClass))
      ..addAll(tracked);
    if (_latest.length > 50) {
      _latest.removeRange(0, _latest.length - 50);
    }
  }

  @visibleForTesting
  void ingestForTest(VisionDetection detection) => _ingest(detection);

  @visibleForTesting
  void noteWithheldMotionForTest() {
    _withheldMotionSeen = true;
    _withheldMotionAt = DateTime.now();
  }

  bool get withheldMotionSeen => _withheldMotionSeen;

  /// One line for the chat status reply ("what do you see").
  /// Empty when there is nothing to say — the controller omits it.
  /// A feed that went quiet says so ("gone quiet"), never "live"
  /// — the freshness gate in [visionConnected] decides, not the
  /// latched [visionEverConnected].
  String visionSummaryLine() {
    final latest = latestDetections;
    if (latest.isNotEmpty) {
      return 'Vision: ${VisionNarrator.describeLatest(latest)}';
    }
    if (hasWithheldMotionOnly) {
      return 'Vision: motion detected (class withheld).';
    }
    if (_feeds.isEmpty) return '';
    if (!visionConnected() && visionEverConnected) {
      return 'Vision: camera feed has gone quiet — no announce or '
          'sighting in the last minute.';
    }
    final connected = _feeds.where((f) => f.available).toList();
    if (connected.isEmpty) {
      return 'Vision: ${_feeds.first.statusLine}';
    }
    return 'Vision: ${connected.map((f) => f.label).join(', ')} '
        'connected — nothing in view.';
  }

  /// Snapshot rows for the Qwen model context (capped, no boxes for
  /// withheld classes — person detections never reach here — and
  /// NO RANGE: vision tells the model WHAT something is and which
  /// DIRECTION it moves, never how far away it is, so `range_mm`
  /// is stripped here even when stereo depth measured it. The raw
  /// detection keeps its range for the app; only the model
  /// context drops it (the system prompt carries the same rule).
  List<Map<String, Object?>> snapshotDetections({int max = 5}) =>
      latestDetections.take(max).map((d) {
        final row = d.toJson();
        row.remove('range_mm');
        return row;
      }).toList();

  Future<void> startAll() async {
    for (final f in _feeds) {
      await f.start();
    }
  }

  Future<void> stopAll() async {
    for (final f in _feeds) {
      await f.stop();
    }
  }

  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    for (final f in _feeds) {
      f.dispose();
    }
    _feeds.clear();
    _feedSubs.clear();
    _latest.clear();
    _cameras.clear();
  }
}
