/// EUD camera sensor — wire protocol + honest-scope constants
/// (Dec 15 2026, Jeremy). EXPERIMENTAL, UNVERIFIED on a real EUD.
///
/// An Android end-user device (phone) the operator explicitly
/// enables becomes a camera sensor for the hub:
///
/// * Producer (Android, [EudCameraService] foreground service,
///   CameraX + ML Kit object detection): MJPEG over HTTP on
///   [eudMjpegPort] (`/stream`, `/status`), sightings + announces
///   on UDP 49160.
/// * Hub (any platform): [EudCameraFeed] hears the announce,
///   auto-connects the MJPEG tile in universal cameras, and the
///   sightings ride the EXISTING corroboration paths — `VISION`
///   into the vision layer (chat_vision.dart) and `DETECT` into
///   the sensor-observation store (generic_sensor_driver.dart,
///   upgrade-only, capped). Corroboration ONLY: an EUD sighting
///   never creates, upgrades-by-itself, or vetoes a tripwire
///   detection; the RF tripwire stays detection authority.
///
/// Person boundary (hard, same as every camera): object CLASS
/// only, never facial ID, never a person label on the wire.
/// ML Kit's bundled object detector returns coarse categories
/// (fashion good / home good / food / place / plant) — it has no
/// person class and no vehicle/aircraft class. That is stated
/// plainly in the UI/docs instead of pretending COCO coverage.
/// [eudFilterSightings] drops any person-class label before a
/// datagram is built, so a future detector swap cannot leak one.
///
/// This file is the canonical wire spec. The Android service
/// (EudCameraService.java) mirrors these JSON shapes because it
/// must keep emitting with the screen off, when the Dart isolate
/// may be paused. Keep the two in sync; the tests here pin the
/// shapes the hub parsers accept.
library;

import 'chat_vision.dart';

/// MJPEG/status HTTP port on the EUD. Beside the OAK bridge's
/// 49162 so field-kit ports stay in one memorable block.
const int eudMjpegPort = 49163;

/// UDP sighting/announce port — the shared sensor bus.
const int eudUdpPort = 49160;

/// Sensor-id prefix for EUD cameras: `eud:<device-id>`.
const String eudSensorPrefix = 'eud:';

/// Announce cadence. The hub staleness horizon is 60 s
/// ([visionCameraStaleAfter]), so 15 s tolerates three lost
/// datagrams before the tile reads gone-quiet.
const Duration eudAnnounceInterval = Duration(seconds: 15);

/// Minimum confidence for a sighting to leave the EUD.
const double eudMinConfidence = 0.5;

/// ML Kit coarse category -> wire label. Anything unmapped is
/// dropped, never guessed into a class it is not.
const Map<String, String> eudMlKitClassMap = {
  'fashion good': 'fashion_good',
  'home good': 'home_good',
  'food': 'food',
  'place': 'place',
  'plant': 'plant',
};

/// Map one raw detector label to its wire label, or null when
/// the label must not leave the device (person class, unknown
/// category, empty). Case/underscore-insensitive.
String? eudWireLabel(String raw) {
  final norm = raw.trim().toLowerCase().replaceAll('_', ' ');
  if (norm.isEmpty || norm == visionWithheldClass) return null;
  return eudMlKitClassMap[norm];
}

/// One on-device sighting, before it becomes datagrams.
class EudSighting {
  const EudSighting({
    required this.label,
    required this.confidence,
    this.bbox,
    this.trackId,
    this.motionOnly = false,
  });

  /// Wire label (already through [eudWireLabel]), or `motion`
  /// for a frame-difference sighting with no class.
  final String label;
  final double confidence;
  final VisionBBox? bbox;
  final int? trackId;

  /// True for frame-diff motion with no object class. Motion
  /// sightings emit VISION only (no DETECT class claim).
  final bool motionOnly;
}

/// Drop person-class / unmapped / low-confidence sightings.
/// The producer runs this before building any datagram; the
/// hub's VisionService person filter is the second wall.
List<EudSighting> eudFilterSightings(List<EudSighting> raw) => [
      for (final s in raw)
        if (s.confidence.isFinite &&
            s.confidence >= eudMinConfidence &&
            s.confidence <= 1 &&
            (s.motionOnly
                ? s.label == 'motion'
                : eudWireLabel(s.label) != null))
          s,
    ];

/// Bearing offset from camera centre for a box, degrees
/// (negative = left). Null without a box or a known HFOV —
/// a bearing is never invented from an unknown lens.
double? eudBearingRelDeg(VisionBBox? bbox, double? hfovDeg) {
  if (bbox == null || hfovDeg == null || !hfovDeg.isFinite || hfovDeg <= 0) {
    return null;
  }
  return bearingFromBoxCentre(bbox.cx, hfovDeg);
}

/// `sensor_announce` datagram: registers the camera with the
/// hub and carries the MJPEG stream URL for auto-connect.
/// [streamUrl] is null when the EUD has no LAN address yet —
/// the announce still registers the sensor, the tile then says
/// no stream address instead of guessing one.
Map<String, Object?> eudAnnounceJson({
  required String sensorId,
  required String deviceName,
  String? streamUrl,
  double? hfovDeg,
  double? headingDeg,
  String detectorStatus = 'ok',
  int detectorErrors = 0,
  int? batteryPct,
  String? thermal,
  double? lat,
  double? lon,
  required DateTime at,
}) =>
    {
      'type': 'sensor_announce',
      'kind': 'camera',
      'sensor': sensorId,
      'camera': {
        'kind': 'eud',
        'name': deviceName,
        'has_depth': false,
        'has_onboard_ai': true,
        if (hfovDeg != null) 'hfov_deg': hfovDeg,
        if (streamUrl != null) 'stream_url': streamUrl,
        'notes': 'Android EUD camera (ML Kit coarse classes, '
            'corroboration only)',
      },
      if (headingDeg != null) 'heading_deg': headingDeg % 360,
      'detector': {'status': detectorStatus, 'tick_errors': detectorErrors},
      if (batteryPct != null) 'battery_pct': batteryPct,
      if (thermal != null) 'thermal': thermal,
      if (lat != null && lon != null) 'lat': lat,
      if (lat != null && lon != null) 'lon': lon,
      't': at.toUtc().millisecondsSinceEpoch / 1000.0,
    };

/// `VISION` sighting datagram for the vision layer. Bearing is
/// compass only when the operator declared the camera heading;
/// without it no bearing_deg is sent (the parser withholds
/// unproven bearings anyway) and the box carries direction.
Map<String, Object?> eudVisionJson({
  required String sensorId,
  required EudSighting sighting,
  double? hfovDeg,
  double? headingDeg,
  required DateTime at,
}) {
  final rel = eudBearingRelDeg(sighting.bbox, hfovDeg);
  return {
    'type': 'sensor_obs',
    'obs': 'VISION',
    'sensor': sensorId,
    'label': sighting.label,
    'confidence': sighting.confidence,
    if (sighting.bbox != null)
      'bbox': [
        sighting.bbox!.xmin,
        sighting.bbox!.ymin,
        sighting.bbox!.xmax,
        sighting.bbox!.ymax,
      ],
    if (sighting.trackId != null) 'track_id': sighting.trackId,
    if (rel != null && headingDeg != null)
      'bearing_deg': normaliseBearing(headingDeg + rel),
    if (headingDeg != null) 'heading_deg': headingDeg % 360,
    'model': 'mlkit-object-detection',
    't': at.toUtc().millisecondsSinceEpoch / 1000.0,
  };
}

/// `DETECT` sighting datagram for the sensor-observation store
/// (upgrade-only corroboration, capped +0.15 by the model).
/// No `dist_m`, ever: a monocular phone camera has no range,
/// and range is never estimated from box size. Null for
/// motion-only sightings (no class claim to corroborate with).
Map<String, Object?>? eudDetectJson({
  required String sensorId,
  required EudSighting sighting,
  double? hfovDeg,
  double? headingDeg,
  double? lat,
  double? lon,
  required DateTime at,
}) {
  if (sighting.motionOnly) return null;
  final rel = eudBearingRelDeg(sighting.bbox, hfovDeg);
  return {
    'type': 'sensor_obs',
    'obs': 'DETECT',
    'sensor': sensorId,
    'label': sighting.label,
    'confidence': sighting.confidence,
    if (rel != null) 'bearing_rel_deg': rel,
    if (rel != null && headingDeg != null)
      'bearing_deg': normaliseBearing(headingDeg + rel),
    'cam': 'eud-rear',
    if (lat != null && lon != null) 'lat': lat,
    if (lat != null && lon != null) 'lon': lon,
    't': at.toUtc().millisecondsSinceEpoch / 1000.0,
  };
}

/// One EUD camera as the hub knows it, from its announce.
class EudCameraDevice {
  const EudCameraDevice({
    required this.sensorId,
    required this.name,
    this.streamUrl,
    this.headingDeg,
    this.detectorStatus,
    this.batteryPct,
    this.thermal,
    required this.lastAnnounceAt,
  });

  final String sensorId;
  final String name;

  /// MJPEG URL from the announce, null when the EUD reported
  /// no LAN address. Only http:// URLs on [eudMjpegPort] are
  /// accepted by the parser — an announce must not point the
  /// hub's tile at an arbitrary internal service.
  final String? streamUrl;
  final double? headingDeg;
  final String? detectorStatus;
  final int? batteryPct;
  final String? thermal;
  final DateTime lastAnnounceAt;

  String get feedId => sensorId;
  bool isStaleAt(DateTime now) =>
      now.difference(lastAnnounceAt) > visionCameraStaleAfter;
  bool get isStale => isStaleAt(DateTime.now());

  String get statusLine {
    if (isStale) {
      return 'gone quiet — last announce '
          '${visionAgeString(DateTime.now().difference(lastAnnounceAt))}';
    }
    final bits = <String>[
      if (streamUrl == null) 'no stream address' else 'streaming',
      if (detectorStatus == 'failing') 'detector failing',
      if (batteryPct != null) 'battery $batteryPct%',
      if (thermal != null && thermal != 'none') 'thermal $thermal',
    ];
    return bits.join(' · ');
  }
}

/// Parse an EUD `sensor_announce`. Null for anything that is
/// not a well-formed EUD camera announce. Never throws.
EudCameraDevice? parseEudAnnounceJson(Map<String, dynamic> j,
    {DateTime? receivedAt}) {
  try {
    if ('${j['type']}' != 'sensor_announce') return null;
    if ('${j['kind'] ?? ''}'.toLowerCase() != 'camera') return null;
    final id = '${j['sensor'] ?? ''}'.trim();
    if (!id.startsWith(eudSensorPrefix) ||
        id.length <= eudSensorPrefix.length) {
      return null;
    }
    final cam = j['camera'];
    if (cam is! Map) return null;
    if ('${cam['kind'] ?? ''}'.toLowerCase() != 'eud') return null;
    final name = '${cam['name'] ?? ''}'.trim();
    if (name.isEmpty) return null;
    String? streamUrl;
    final rawUrl = cam['stream_url'];
    if (rawUrl is String) {
      final uri = Uri.tryParse(rawUrl.trim());
      // SSRF guard: the tile fetches this URL, so only the EUD
      // MJPEG shape is accepted — http, the EUD port, /stream.
      if (uri != null &&
          uri.scheme == 'http' &&
          uri.port == eudMjpegPort &&
          uri.path == '/stream' &&
          uri.host.isNotEmpty) {
        streamUrl = uri.toString();
      }
    }
    final heading = j['heading_deg'];
    final detector = j['detector'];
    String? detectorStatus;
    if (detector is Map) {
      final s = '${detector['status'] ?? ''}'.trim().toLowerCase();
      if (s == 'ok' || s == 'failing') detectorStatus = s;
    }
    final batt = j['battery_pct'];
    final thermal = j['thermal'];
    return EudCameraDevice(
      sensorId: id,
      name: name,
      streamUrl: streamUrl,
      headingDeg:
          heading is num && heading.isFinite ? heading.toDouble() % 360 : null,
      detectorStatus: detectorStatus,
      batteryPct:
          batt is num && batt.isFinite ? batt.toInt().clamp(0, 100) : null,
      thermal: thermal is String && thermal.isNotEmpty ? thermal : null,
      lastAnnounceAt: receivedAt ?? DateTime.now(),
    );
  } catch (_) {
    return null;
  }
}

/// The honest Android constraints, shown in the enable UI and
/// docs/eud-camera.md. One source so UI and docs cannot drift
/// into overclaiming folded/screen-off operation.
const List<String> eudConstraintLines = [
  'Start it with the app open and the screen on. Android only '
      'lets a camera foreground service start from the foreground '
      'with the camera permission granted (while-in-use).',
  'Screen-off / folded: the foreground service + persistent '
      'notification keep it running on many devices, but Android '
      'version and OEM battery policy can still stop it, and a '
      'folded phone may cover or switch the camera. Treat '
      'screen-off as best-effort, never guaranteed — the hub tile '
      'shows gone-quiet honestly when announces stop.',
  'The system camera privacy indicator and the persistent '
      'notification stay visible the whole time it runs. There '
      'is no hidden mode.',
  'Battery and heat: continuous camera + detection + streaming '
      'is heavy. Expect fast drain and thermal throttling; the '
      'service cuts frame rate when hot and reports battery/'
      'thermal in its status. Plug in for anything long.',
  'Classes are coarse (ML Kit: fashion/home goods, food, '
      'place, plant) plus motion. No person ID, no facial '
      'recognition, no vehicle/aircraft class, no range.',
  'Sightings corroborate only — they never trigger the '
      'tripwire by themselves.',
];
