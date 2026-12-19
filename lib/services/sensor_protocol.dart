/// Outride Sensor Protocol — the wire format for "if it can sense
/// something, it feeds Outride."
///
/// Two transports, one data model ([SensorObservation]):
///
/// 1. UART text lines (from a sensor wired to a node's serial port):
///      RANGE lidar1 12.4 45
///      RANGE tof1 3.2
///      BEARING micarray 137 0.8
///      SPECTRUM mic1 120:0.2,240:0.9,480:0.15
///      BINARY pir1 1
///      ENERGY rf1 -67
///      MOTION cam1 zone=3
///      MOTION cam1
///      WIND anem1 4.2 6.1          (wind_ms [gust_ms])
///    And the legacy form (still parsed, as ENERGY):
///      SENSOR <name> <rssi_dbm>
///
/// 2. UDP 49160 JSON (node → app, or anything → app):
///      {"type":"sensor_obs","obs":"RANGE","sensor":"lidar1",
///       "dist_m":12.4,"angle_deg":45,"lat":..,"lon":..}
///      {"type":"sensor_obs","obs":"CSI","sensor":"csi_ap_buffalo",
///       "dev_hz":12.4,"pairs_active":19,"path_loss_db":54.0,
///       "link":"ap:buffalo","wind_ms":1.8,"wind_gated":false,"t":..}
///      {"type":"sensor_obs","obs":"WIND","sensor":"anem_1",
///       "wind_ms":4.2,"gust_ms":6.1,"t":..}
///      {"type":"sensor_obs","obs":"DETECT","sensor":"voxl2_starling",
///       "label":"person","confidence":0.82,"bearing_deg":137.0,
///       "bearing_rel_deg":12.5,"dist_m":null,
///       "cam":"hires_small_color","t":..}
///      {"type":"sensor_obs","obs":"POSE","sensor":"voxl2_starling",
///       "x_m":12.4,"y_m":-3.1,"z_m":8.0,"heading_deg":137.0,
///       "speed_mps":2.3,"quality":0.85,"state":"OK","t":..}
///      {"type":"sensor_obs","obs":"VOXL_STATUS","sensor":"voxl2_starling",
///       "cameras":["hires_small_color"],"tflite_running":true,
///       "model":"yolov11n","sdk":"1.8.1","t":..}
///
/// 3. Registration — `sensor_announce` (not `sensor_obs`):
///      {"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling",
///       "model":"Starling 2 Max","cameras":["hires_small_color"],
///       "sdk":"1.8.1","t":..}
///    Handled by [GenericSensorDriver] before the `sensor_obs`
///    dispatch; a malformed announce is dropped silently, never
///    counted malformed, never thrown.
///
/// The parser is LENIENT BY DESIGN: malformed lines are logged and
/// skipped, never thrown. A chatty broken sensor must not take down
/// the ingest path. [parseLine] and [parseUdpJson] never throw.
/// Unknown `obs` verbs are skipped per the §1c parser contract (a
/// future sensor must not break today's app).
///
/// Field reference (all numbers finite-checked; NaN/Inf rejected):
/// - RANGE:   <sensor> <dist_m> [angle_deg]
/// - BEARING: <sensor> <deg_0-360> [confidence_0-1, default 0.5]
/// - SPECTRUM:<sensor> <hz:mag,hz:mag,...>   (1..64 bins)
/// - BINARY:  <sensor> <0|1|true|false>
/// - ENERGY:  <sensor> <level_db>
/// - MOTION:  <sensor> [zone=<id>] [label=<text>]
/// - WIND:    <sensor> <wind_ms> [gust_ms]
/// - CSI:     UDP JSON only (see [CsiObservation])
/// - DETECT:  UDP JSON only for the full shape (see §5.1 of
///   voxl_integration_spec.md); UART form `DETECT <sensor> <label>
///   <confidence> [bearing_deg] [dist_m]` (bearing_rel_deg / cam
///   are UDP-only). POSE / VOXL_STATUS: UDP JSON only (like CSI/WIND).
/// - sensor_announce: UDP JSON only (see [VoxlAnnounceObservation])
library;

import 'dart:math' as math;

import '../models/sensor_observation.dart';

/// Result of parsing one wire message.
class SensorParseResult {
  const SensorParseResult(this.observation, this.warning);
  final SensorObservation? observation;

  /// Non-null when the line was malformed (observation is null then).
  /// For the log; throttled by the caller.
  final String? warning;
}

/// Result of parsing one CSI wire message.
class CsiParseResult {
  const CsiParseResult(this.observation, this.warning);
  final CsiObservation? observation;
  final String? warning;
}

/// Result of parsing one WIND wire message.
class WindParseResult {
  const WindParseResult(this.observation, this.warning);
  final WindObservation? observation;
  final String? warning;
}

/// Result of parsing one VOXL POSE wire message.
class VoxlPoseParseResult {
  const VoxlPoseParseResult(this.observation, this.warning);
  final VoxlPoseObservation? observation;
  final String? warning;
}

/// Result of parsing one VOXL_STATUS wire message.
class VoxlStatusParseResult {
  const VoxlStatusParseResult(this.observation, this.warning);
  final VoxlStatusObservation? observation;
  final String? warning;
}

/// CSI motion observation (esp32_csi_pipeline_spec.md).
///
/// One ESP32's WiFi-CSI motion channel: symmetric-subcarrier phase
/// averaging in firmware, Hz-deviation metric per 1 s window. This is
/// meters-class *disturbance on a link*, not a target at a coordinate —
/// tripwire, not radar. Never identity, never classification of what
/// moved; dev_hz bands are size-class heuristics with confidence.
class CsiObservation {
  const CsiObservation({
    required this.sensorId,
    required this.timestamp,
    required this.devHz,
    this.pairsActive,
    this.pathLossDb,
    this.link,
    this.windMs,
    this.windGated = true,
    this.sensorLat,
    this.sensorLon,
  });

  final String sensorId;
  final DateTime timestamp;

  /// Hz-deviation of the averaged phase time series (req).
  final double devHz;

  /// Subcarrier pairs above the noise floor (opt).
  final int? pairsActive;

  /// Firmware's path-loss estimate in dB (opt — the app re-derives).
  final double? pathLossDb;

  /// AP/link id the motion is attributed to (opt).
  final String? link;

  /// Local wind at the node, m/s (opt).
  final double? windMs;

  /// True when this window's motion claim was suppressed by the wind
  /// gate. Defaults true (fail-safe): without wind data the feature is
  /// OFF, not degraded.
  final bool windGated;

  final double? sensorLat;
  final double? sensorLon;

  /// Staleness horizon: 30 s (ENERGY-class cadence).
  static const Duration stalenessHorizon = Duration(seconds: 30);

  bool get isStale =>
      DateTime.now().difference(timestamp) > stalenessHorizon;

  bool isStaleAt(DateTime now) =>
      now.difference(timestamp) > stalenessHorizon;

  /// Size-class band from the paper's outdoor operating points —
  /// starting estimates to field-calibrate, not constants.
  CsiBand get band {
    if (devHz < 3) return CsiBand.noise;
    if (devHz < 10) return CsiBand.smallMover;
    if (devHz < 30) return CsiBand.personAnimal;
    return CsiBand.vehicleClass;
  }
}

/// CSI Hz-deviation bands (heuristic size classes, never identities).
enum CsiBand {
  /// < 3 Hz: below the paper's bird floor — noise; no claim.
  noise,

  /// 3–10 Hz: small-mover band (crow-class ~5 Hz).
  smallMover,

  /// 10–30 Hz: person/animal class.
  personAnimal,

  /// > 30 Hz: vehicle-class intrusion (paper's SUV floor).
  vehicleClass,
}

/// Wind observation (anemometer module / operator gate / weather API).
class WindObservation {
  const WindObservation({
    required this.sensorId,
    required this.timestamp,
    required this.windMs,
    this.gustMs,
    this.sensorLat,
    this.sensorLon,
  });

  final String sensorId;
  final DateTime timestamp;

  /// Wind speed, m/s (req).
  final double windMs;

  /// Gust speed, m/s (opt).
  final double? gustMs;

  final double? sensorLat;
  final double? sensorLon;

  /// Staleness horizon: 5 min (weather changes slowly; a stale wind
  /// reading fails safe to wind_gated).
  static const Duration stalenessHorizon = Duration(minutes: 5);

  bool get isStale =>
      DateTime.now().difference(timestamp) > stalenessHorizon;

  /// Suzuki's gate: motion claims suppressed at/above 3.5 m/s.
  bool get exceedsGate => windMs >= 3.5;
}

/// VIO state from `vio_data_t.state` (voxl-open-vins-server).
enum VoxlVioState {
  /// VIO tracking normally; the pose may feed corroboration geometry
  /// (with quality ≥ 0.5 — see [VoxlPoseObservation.isUsable]).
  ok,

  /// Still initializing; a pose may be present but is never usable.
  initializing,

  /// VIO failed (or the state string was unknown/missing — fail-safe
  /// to failed, never usable). Stored as "VIO failed" status.
  failed,
}

/// VOXL VIO pose observation (voxl_integration_spec.md §5.2).
///
/// The drone's own position in the VIO LOCAL frame (meters relative
/// to the VIO origin / takeoff, FRD: x forward, y right, z down).
/// This is NOT GPS: the app must NEVER present these coordinates as
/// latitude/longitude or plot them on the map as a GPS fix. POSE is
/// the sensor's position, not a track — it updates where the VOXL
/// node is so DETECT bearings can be resolved against tracks; it
/// never creates a track by itself.
class VoxlPoseObservation {
  const VoxlPoseObservation({
    required this.sensorId,
    required this.timestamp,
    required this.xM,
    required this.yM,
    required this.zM,
    this.headingDeg,
    this.speedMps,
    this.quality = 0.0,
    this.state = VoxlVioState.failed,
    this.sensorLat,
    this.sensorLon,
  });

  final String sensorId;
  final DateTime timestamp;

  /// VIO local-frame position, meters (FRD: x forward, y right,
  /// z down). Required, finite.
  final double xM;
  final double yM;
  final double zM;

  /// Drone heading clockwise from north, when known (VIO yaw +
  /// takeoff alignment, or PX4 heading). Null when unknown — never
  /// zero-filled.
  final double? headingDeg;

  /// |velocity| from `vel_imu_wrt_vio`, m/s (opt, >= 0).
  final double? speedMps;

  /// `vio_data_t.quality`, 0..1. Defaults 0.0 (fail-safe: a pose
  /// with no quality is never usable).
  final double quality;

  /// VIO state; unknown/missing wire values parse to failed.
  final VoxlVioState state;

  /// GPS position of the DRONE, when the bridge knows it. Null in
  /// v1 — the VIO local frame is NEVER smuggled into lat/lon.
  final double? sensorLat;
  final double? sensorLon;

  /// Staleness horizon: 30 s (same as CSI/ENERGY cadence).
  static const Duration stalenessHorizon = Duration(seconds: 30);

  bool get isStale =>
      DateTime.now().difference(timestamp) > stalenessHorizon;

  bool isStaleAt(DateTime now) =>
      now.difference(timestamp) > stalenessHorizon;

  /// Usable for corroboration geometry: state OK and quality ≥ 0.5.
  /// Usability is decided by the CONSUMER, not the parser — a pose
  /// with state != OK or quality < 0.5 is still a valid parse
  /// (shown as DEGRADED / FAILED, never used for geometry).
  bool get isUsable => state == VoxlVioState.ok && quality >= 0.5;

  /// Field-local (x east, y north) offset of the drone from the VIO
  /// origin, rotating the FRD pose by [headingDeg] (clockwise from
  /// north). The caller anchors the VIO origin in the field frame;
  /// this model stays projection-free (see AppState
  /// `_voxlDetectGeometry` for the v1 anchor assumption).
  ({double x, double y}) fieldOffsetMeters(double headingDeg) {
    final hr = headingDeg * math.pi / 180.0;
    final sinH = math.sin(hr);
    final cosH = math.cos(hr);
    return (
      x: xM * sinH + yM * cosH,
      y: xM * cosH - yM * sinH,
    );
  }
}

/// VOXL bridge status observation (voxl_integration_spec.md §5.3).
///
/// Heartbeat from the bridge every 30 s + on start: which cameras
/// feed detection, whether `voxl-tflite-server` is running, which
/// model and SDK version. Also what keeps the card out of "stale":
/// a node that announced but sends nothing for > 30 s reads Standby.
class VoxlStatusObservation {
  const VoxlStatusObservation({
    required this.sensorId,
    required this.timestamp,
    this.cameras = const [],
    this.tfliteRunning = false,
    this.model,
    this.sdk,
  });

  final String sensorId;
  final DateTime timestamp;

  /// Camera pipe names feeding detection (from bridge config).
  final List<String> cameras;

  /// Whether `voxl-tflite-server` is running.
  final bool tfliteRunning;

  /// Model file / architecture in use.
  final String? model;

  /// VOXL SDK version.
  final String? sdk;

  /// Staleness horizon: 60 s (30 s cadence + margin).
  static const Duration stalenessHorizon = Duration(seconds: 60);

  bool get isStale =>
      DateTime.now().difference(timestamp) > stalenessHorizon;

  bool isStaleAt(DateTime now) =>
      now.difference(timestamp) > stalenessHorizon;
}

/// VOXL node registration (voxl_integration_spec.md §5.4).
///
/// Sent by the bridge on start and every 30 s to UDP 49160
/// (default: subnet broadcast). Registration, not a measurement:
/// on first announce the app registers the node with no operator
/// action; the card appears and reads Standby until DETECT / POSE /
/// STATUS traffic arrives fresh.
class VoxlAnnounceObservation {
  const VoxlAnnounceObservation({
    required this.sensorId,
    required this.timestamp,
    this.model,
    this.cameras = const [],
    this.sdk,
  });

  final String sensorId;
  final DateTime timestamp;

  /// Airframe / board model (e.g. `Starling 2 Max`).
  final String? model;

  /// Camera pipe names feeding detection.
  final List<String> cameras;

  /// VOXL SDK version.
  final String? sdk;
}


/// Outride Marker status (field_kit/marker): illuminator platform
/// GPS + baseline validity. GPS here is real lat/lon, never VIO.
/// baselineValid=false means receivers must gate disturbance claims.
class MarkerStatusObservation {
  const MarkerStatusObservation({required this.sensorId, required this.timestamp,
    required this.state, required this.baselineValid, this.lat, this.lon,
    this.altM, this.headingDeg, this.speedMps, this.posSource, this.posAgeS});
  final String sensorId; final DateTime timestamp;
  final String state; final bool baselineValid;
  final double? lat; final double? lon; final double? altM;
  final double? headingDeg; final double? speedMps;
  final String? posSource; final double? posAgeS;
  static const Duration stalenessHorizon = Duration(seconds: 30);
  bool isStaleAt(DateTime now) => now.difference(timestamp) > stalenessHorizon;
}

class SensorProtocol {
  /// Parse one UART text line. Never throws.
  static SensorParseResult parseLine(String line, {DateTime? at}) {
    final now = at ?? DateTime.now();
    final t = line.trim();
    if (t.isEmpty || t.startsWith('#')) {
      return const SensorParseResult(null, null); // comment/blank: silent
    }
    try {
      return SensorParseResult(_parseInner(t, now), null);
    } catch (e) {
      return SensorParseResult(null, 'unparseable sensor line: "$t" ($e)');
    }
  }

  static SensorObservation? _parseInner(String t, DateTime now) {
    final parts = t.split(RegExp(r'\s+'));
    if (parts.isEmpty) return null;
    final verb = parts[0].toUpperCase();

    // Legacy form: SENSOR <name> <rssi_dbm> → ENERGY.
    if (verb == 'SENSOR') {
      if (parts.length < 3) return null;
      final level = _finite(parts[2]);
      if (level == null) return null;
      return SensorObservation(
        type: SensorObsType.energy,
        sensorId: _id(parts[1]),
        timestamp: now,
        levelDb: level,
      );
    }

    if (parts.length < 2) return null;
    final id = _id(parts[1]);
    if (id.isEmpty) return null;

    switch (verb) {
      case 'RANGE':
        if (parts.length < 3) return null;
        final d = _finite(parts[2]);
        if (d == null || d <= 0 || d > 100000) return null;
        double? angle;
        if (parts.length >= 4) {
          angle = _finite(parts[3]);
          if (angle == null) return null;
          angle = angle % 360;
        }
        return SensorObservation(
          type: SensorObsType.range,
          sensorId: id,
          timestamp: now,
          distanceM: d,
          angleDeg: angle,
        );
      case 'BEARING':
        if (parts.length < 3) return null;
        final b = _finite(parts[2]);
        if (b == null) return null;
        var conf = 0.5;
        if (parts.length >= 4) {
          final c = _finite(parts[3]);
          if (c == null) return null;
          conf = c.clamp(0.0, 1.0).toDouble();
        }
        return SensorObservation(
          type: SensorObsType.bearing,
          sensorId: id,
          timestamp: now,
          bearingDeg: b % 360,
          confidence: conf,
        );
      case 'SPECTRUM':
        if (parts.length < 3) return null;
        final freqs = <double>[];
        final mags = <double>[];
        for (final bin in parts[2].split(',')) {
          final kv = bin.split(':');
          if (kv.length != 2) return null;
          final f = _finite(kv[0]);
          final m = _finite(kv[1]);
          if (f == null || m == null || f <= 0) return null;
          freqs.add(f);
          mags.add(m);
          if (freqs.length > 64) return null;
        }
        if (freqs.isEmpty) return null;
        return SensorObservation(
          type: SensorObsType.spectrum,
          sensorId: id,
          timestamp: now,
          freqHz: freqs,
          magnitudes: mags,
        );
      case 'BINARY':
        if (parts.length < 3) return null;
        final v = parts[2].toLowerCase();
        final on = v == '1' || v == 'true';
        final off = v == '0' || v == 'false';
        if (!on && !off) return null;
        return SensorObservation(
          type: SensorObsType.binary,
          sensorId: id,
          timestamp: now,
          triggered: on,
        );
      case 'ENERGY':
        if (parts.length < 3) return null;
        final level = _finite(parts[2]);
        if (level == null) return null;
        return SensorObservation(
          type: SensorObsType.energy,
          sensorId: id,
          timestamp: now,
          levelDb: level,
        );
      case 'MOTION':
        String? zone;
        String? label;
        for (final kv in parts.skip(2)) {
          final i = kv.indexOf('=');
          if (i <= 0) continue;
          final k = kv.substring(0, i).toLowerCase();
          final v = kv.substring(i + 1);
          if (v.isEmpty) continue;
          if (k == 'zone') {
            zone = v;
          } else if (k == 'label') {
            label = v;
          }
        }
        return SensorObservation(
          type: SensorObsType.motion,
          sensorId: id,
          timestamp: now,
          zone: zone,
          zoneLabel: label,
        );
      case 'DETECT':
        // DETECT <sensor> <label> <confidence> [bearing_deg] [dist_m]
        // (bearing_rel_deg / cam are UDP-only — a UART round-trip
        // drops them; the UDP JSON form is canonical and lossless.)
        if (parts.length < 4) return null;
        final label = _label(parts[2]);
        if (label.isEmpty) return null;
        final conf = _finite(parts[3]);
        if (conf == null) return null;
        double? b;
        double? d;
        if (parts.length >= 5) {
          b = _finite(parts[4]);
          if (b == null) return null;
        }
        if (parts.length >= 6) {
          d = _finite(parts[5]);
          if (d == null || d <= 0 || d > 100000) return null;
        }
        return SensorObservation(
          type: SensorObsType.detect,
          sensorId: id,
          timestamp: now,
          detectLabel: label,
          confidence: conf.clamp(0.0, 1.0).toDouble(),
          bearingDeg: b == null ? null : b % 360,
          distanceM: d,
        );
      case 'WIND':
        // WIND has its own typed model (not a SensorObservation); the
        // UART path surfaces it via parseWindLine. Here: skip silently
        // so the generic sensor-bus parser doesn't call it malformed.
        return null;
      default:
        return null;
    }
  }

  /// Parse one UDP JSON datagram body. Never throws.
  ///
  /// Accepted shapes:
  ///   {"type":"sensor_obs","obs":"RANGE","sensor":"lidar1",
  ///    "dist_m":12.4,"angle_deg":45,"lat":..,"lon":..}
  /// The "t" field (unix seconds) overrides the receive time when
  /// present and sane; otherwise receive time is used.
  static SensorParseResult parseUdpJson(Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    final now = receivedAt ?? DateTime.now();
    try {
      return SensorParseResult(_parseUdpInner(j, now), null);
    } catch (e) {
      return SensorParseResult(null, 'unparseable sensor_obs JSON ($e)');
    }
  }

  static SensorObservation? _parseUdpInner(
      Map<String, dynamic> j, DateTime now) {
    if ('${j['type']}' != 'sensor_obs') return null;
    final obs = '${j['obs']}'.toUpperCase();
    final id = _id('${j['sensor'] ?? ''}');
    if (id.isEmpty) return null;

    DateTime ts = now;
    final t = j['t'];
    if (t is num && t.isFinite && t > 946684800 && t < 4102444800) {
      ts = DateTime.fromMillisecondsSinceEpoch((t * 1000).round(),
          isUtc: true);
    }
    double? lat, lon;
    final la = j['lat'];
    final lo = j['lon'];
    if (la is num && lo is num && la.isFinite && lo.isFinite) {
      if (la.abs() <= 90 && lo.abs() <= 180 && (la != 0 || lo != 0)) {
        lat = la.toDouble();
        lon = lo.toDouble();
      }
    }

    // Provenance: the LR20 bridge marks its datagrams
    // `trust: "untrusted"` (raw unauthenticated LoRa, no encryption).
    // Absent = trusted (local wired feed / pre-flag sender). The flag
    // rides on the observation so the bus driver can refuse it a
    // virtual tripwire link and the fleet re-share can keep it marked.
    final untrusted = '${j['trust']}'.toLowerCase() == 'untrusted';

    double? fin(String k) {
      final v = j[k];
      return v is num && v.isFinite ? v.toDouble() : null;
    }

    switch (obs) {
      case 'RANGE':
        final d = fin('dist_m');
        if (d == null || d <= 0 || d > 100000) return null;
        final a = fin('angle_deg');
        return SensorObservation(
          type: SensorObsType.range,
          sensorId: id,
          timestamp: ts,
          sensorLat: lat,
          sensorLon: lon,
          distanceM: d,
          // Relative angle (no camera heading) is not compass:
          // drop it so it can never corroborate as absolute.
          angleDeg: (a == null || j['bearing_relative'] == true)
              ? null
              : a % 360,
          untrusted: untrusted,
        );
      case 'BEARING':
        // Relative bearing (camera-relative, no heading) must
        // never enter the bus as compass.
        if (j['bearing_relative'] == true) return null;
        final b = fin('bearing_deg') ?? fin('deg');
        if (b == null) return null;
        return SensorObservation(
          type: SensorObsType.bearing,
          sensorId: id,
          timestamp: ts,
          sensorLat: lat,
          sensorLon: lon,
          bearingDeg: b % 360,
          confidence:
              (fin('confidence') ?? 0.5).clamp(0.0, 1.0).toDouble(),
          untrusted: untrusted,
        );
      case 'SPECTRUM':
        final f = j['freq_hz'];
        final m = j['magnitudes'];
        if (f is! List || m is! List || f.isEmpty) return null;
        final freqs = <double>[];
        final mags = <double>[];
        for (var i = 0; i < f.length && i < m.length && i < 64; i++) {
          final ff = f[i];
          final mm = m[i];
          if (ff is! num || mm is! num) return null;
          if (!ff.isFinite || !mm.isFinite || ff <= 0) return null;
          freqs.add(ff.toDouble());
          mags.add(mm.toDouble());
        }
        if (freqs.isEmpty) return null;
        return SensorObservation(
          type: SensorObsType.spectrum,
          sensorId: id,
          timestamp: ts,
          sensorLat: lat,
          sensorLon: lon,
          freqHz: freqs,
          magnitudes: mags,
          untrusted: untrusted,
        );
      case 'BINARY':
        // LR20 Fetch: the five trip bools are the source of truth —
        // the same rule as FetchEvent.tryParseBinaryJson. `triggered`
        // is the bridge's OR of them; a crafted datagram whose flag
        // disagrees with the bools (triggered:true, all five false,
        // bfi_trip:true) must not trip the bus while the Fetch view
        // shows no-trip. Derive from the bools whenever any are
        // present; fall back to the flag only when the datagram
        // carries no bools at all (older bridge), and malformed when
        // it carries neither. bfi_trip is never read (BFI is dead).
        bool triggered;
        if (id == 'lr20:fetch-ball') {
          const tripBools = [
            'accel_trip',
            'mic_trip',
            'mmwave_trip',
            'ble_trip',
            'wifi_trip',
          ];
          if (tripBools.any(j.containsKey)) {
            // A garbage `triggered` is still malformed (same rule as
            // the Fetch parser): the bools decide the VALUE, not
            // whether the datagram is sane.
            final v = j['triggered'];
            if (v != null) {
              final sane = v is bool ||
                  v is num ||
                  (v is String &&
                      (v.toLowerCase() == 'true' ||
                          v.toLowerCase() == 'false' ||
                          v == '1' ||
                          v == '0'));
              if (!sane) return null;
            }
            triggered = tripBools.any((k) => _bool(j[k]));
          } else {
            final v = j['triggered'];
            final on = v == true || v == 1 || '${j['value']}' == '1';
            final off = v == false || v == 0 || '${j['value']}' == '0';
            if (!on && !off) return null;
            triggered = on;
          }
        } else {
          final v = j['triggered'];
          final on = v == true || v == 1 || '${j['value']}' == '1';
          final off = v == false || v == 0 || '${j['value']}' == '0';
          if (!on && !off) return null;
          triggered = on;
        }
        return SensorObservation(
          type: SensorObsType.binary,
          sensorId: id,
          timestamp: ts,
          sensorLat: lat,
          sensorLon: lon,
          triggered: triggered,
          untrusted: untrusted,
        );
      case 'ENERGY':
        final level = fin('level_db') ?? fin('rssi_dbm');
        if (level == null) return null;
        return SensorObservation(
          type: SensorObsType.energy,
          sensorId: id,
          timestamp: ts,
          sensorLat: lat,
          sensorLon: lon,
          levelDb: level,
          untrusted: untrusted,
        );
      case 'MOTION':
        return SensorObservation(
          type: SensorObsType.motion,
          sensorId: id,
          timestamp: ts,
          sensorLat: lat,
          sensorLon: lon,
          zone: j['zone'] is String && (j['zone'] as String).isNotEmpty
              ? '${j['zone']}'
              : null,
          zoneLabel:
              j['zone_label'] is String && (j['zone_label'] as String).isNotEmpty
                  ? '${j['zone_label']}'
                  : null,
          untrusted: untrusted,
        );
      case 'DETECT':
        // VOXL object detection (voxl_integration_spec.md §5.1).
        // label non-empty, confidence finite (required — a detection
        // without one is dropped), bearings finite when present,
        // dist_m finite > 0 when present (null in v1).
        final rawLabel = j['label'];
        final detectLabel = rawLabel is String ? _label(rawLabel) : '';
        if (detectLabel.isEmpty) return null;
        final conf = fin('confidence');
        if (conf == null) return null;
        final b = fin('bearing_deg');
        final br = fin('bearing_rel_deg');
        final d = fin('dist_m');
        if (d != null && (d <= 0 || d > 100000)) return null;
        final cam = j['cam'];
        return SensorObservation(
          type: SensorObsType.detect,
          sensorId: id,
          timestamp: ts,
          sensorLat: lat,
          sensorLon: lon,
          detectLabel: detectLabel,
          confidence: conf.clamp(0.0, 1.0).toDouble(),
          bearingDeg: b == null ? null : b % 360,
          bearingRelDeg: br?.clamp(-180.0, 180.0).toDouble(),
          distanceM: d,
          detectCam:
              cam is String && cam.isNotEmpty ? _label(cam) : null,
          // Provenance survives parsing: without this the flag
          // defaulted to false and a fleet round-trip lost it.
          untrusted: untrusted,
        );
      default:
        return null;
    }
  }

  /// Serialize an observation to its UDP JSON form (for node firmware
  /// and bridges speaking back to the app). The `trust` field rides
  /// along so a re-shared observation keeps its provenance: a peer
  /// must be able to tell an untrusted LoRa report from a trusted
  /// local sensor. Parsers ignore unknown fields, so older receivers
  /// just drop it.
  static Map<String, dynamic> toUdpJson(SensorObservation o) {
    final j = <String, dynamic>{
      'type': 'sensor_obs',
      'obs': o.type.name.toUpperCase(),
      'sensor': o.sensorId,
      't': o.timestamp.toUtc().millisecondsSinceEpoch / 1000.0,
      'trust': o.untrusted ? 'untrusted' : 'trusted',
    };
    if (o.sensorLat != null && o.sensorLon != null) {
      j['lat'] = o.sensorLat;
      j['lon'] = o.sensorLon;
    }
    switch (o.type) {
      case SensorObsType.range:
        j['dist_m'] = o.distanceM;
        if (o.angleDeg != null) j['angle_deg'] = o.angleDeg;
      case SensorObsType.bearing:
        j['bearing_deg'] = o.bearingDeg;
        j['confidence'] = o.confidence;
      case SensorObsType.spectrum:
        j['freq_hz'] = o.freqHz;
        j['magnitudes'] = o.magnitudes;
      case SensorObsType.binary:
        j['triggered'] = o.triggered;
      case SensorObsType.energy:
        j['level_db'] = o.levelDb;
      case SensorObsType.motion:
        if (o.zone != null) j['zone'] = o.zone;
        if (o.zoneLabel != null) j['zone_label'] = o.zoneLabel;
      case SensorObsType.detect:
        if (o.detectLabel != null) j['label'] = o.detectLabel;
        j['confidence'] = o.confidence;
        if (o.bearingDeg != null) j['bearing_deg'] = o.bearingDeg;
        if (o.bearingRelDeg != null) {
          j['bearing_rel_deg'] = o.bearingRelDeg;
        }
        if (o.distanceM != null) j['dist_m'] = o.distanceM;
        if (o.detectCam != null) j['cam'] = o.detectCam;
    }
    return j;
  }

  /// Serialize to the UART text form (for documentation / loopback).
  static String toLine(SensorObservation o) {
    switch (o.type) {
      case SensorObsType.range:
        return 'RANGE ${o.sensorId} ${_n(o.distanceM)}'
            '${o.angleDeg != null ? ' ${_n(o.angleDeg)}' : ''}';
      case SensorObsType.bearing:
        return 'BEARING ${o.sensorId} ${_n(o.bearingDeg)} '
            '${o.confidence.toStringAsFixed(2)}';
      case SensorObsType.spectrum:
        final bins = [
          for (var i = 0;
              i < o.freqHz.length && i < o.magnitudes.length;
              i++)
            '${_n(o.freqHz[i])}:${_n(o.magnitudes[i])}'
        ].join(',');
        return 'SPECTRUM ${o.sensorId} $bins';
      case SensorObsType.binary:
        return 'BINARY ${o.sensorId} ${o.triggered == true ? 1 : 0}';
      case SensorObsType.energy:
        return 'ENERGY ${o.sensorId} ${_n(o.levelDb)}';
      case SensorObsType.motion:
        var s = 'MOTION ${o.sensorId}';
        if (o.zone != null) s += ' zone=${o.zone}';
        if (o.zoneLabel != null) s += ' label=${o.zoneLabel}';
        return s;
      case SensorObsType.detect:
        // Positional form: dist_m is emitted only when bearing_deg
        // is also present, or the line would misparse (the UDP JSON
        // form is canonical and lossless).
        var s = 'DETECT ${o.sensorId} ${o.detectLabel ?? ''} '
            '${o.confidence.toStringAsFixed(2)}';
        if (o.bearingDeg != null) {
          s += ' ${_n(o.bearingDeg)}';
          if (o.distanceM != null) s += ' ${_n(o.distanceM)}';
        }
        return s;
    }
  }

  /// True for `obs` verbs this app understands (sensor bus + CSI +
  /// WIND + VOXL DETECT/POSE/VOXL_STATUS). Unknown verbs are SKIPPED
  /// per the §1c parser contract — a future sensor must not break
  /// today's app, and an unknown verb is not a malformed message.
  static bool isKnownVerb(String obs) {
    switch (obs.toUpperCase()) {
      case 'RANGE':
      case 'BEARING':
      case 'SPECTRUM':
      case 'BINARY':
      case 'ENERGY':
      case 'MOTION':
      case 'CSI':
      case 'WIND':
      case 'DETECT':
      case 'POSE':
      case 'VOXL_STATUS':
        return true;
      default:
        return false;
    }
  }

  /// Parse one UDP JSON CSI observation. Never throws.
  ///
  ///   {"type":"sensor_obs","obs":"CSI","sensor":"csi_ap_buffalo",
  ///    "dev_hz":12.4,"pairs_active":19,"path_loss_db":54.0,
  ///    "link":"ap:buffalo","wind_ms":1.8,"wind_gated":false,"t":..}
  ///
  /// `wind_gated` defaults TRUE (fail-safe): without wind data the CSI
  /// motion features are OFF, not degraded.
  static CsiParseResult parseCsiUdpJson(Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    final now = receivedAt ?? DateTime.now();
    try {
      return CsiParseResult(_parseCsiInner(j, now), null);
    } catch (e) {
      return CsiParseResult(null, 'unparseable CSI sensor_obs JSON ($e)');
    }
  }

  static CsiObservation? _parseCsiInner(
      Map<String, dynamic> j, DateTime now) {
    if ('${j['type']}' != 'sensor_obs') return null;
    if ('${j['obs']}'.toUpperCase() != 'CSI') return null;
    final id = _id('${j['sensor'] ?? ''}');
    if (id.isEmpty) return null;
    final dev = j['dev_hz'];
    if (dev is! num || !dev.isFinite || dev < 0) return null;

    DateTime ts = now;
    final t = j['t'];
    if (t is num && t.isFinite && t > 946684800 && t < 4102444800) {
      ts = DateTime.fromMillisecondsSinceEpoch((t * 1000).round(),
          isUtc: true);
    }
    double? lat, lon;
    final la = j['lat'];
    final lo = j['lon'];
    if (la is num && lo is num && la.isFinite && lo.isFinite) {
      if (la.abs() <= 90 && lo.abs() <= 180 && (la != 0 || lo != 0)) {
        lat = la.toDouble();
        lon = lo.toDouble();
      }
    }
    double? fin(String k) {
      final v = j[k];
      return v is num && v.isFinite ? v.toDouble() : null;
    }

    final pairs = j['pairs_active'];
    final link = j['link'];
    final wg = j['wind_gated'];
    return CsiObservation(
      sensorId: id,
      timestamp: ts,
      devHz: dev.toDouble(),
      pairsActive: pairs is num ? pairs.toInt() : null,
      pathLossDb: fin('path_loss_db'),
      link: link is String && link.isNotEmpty ? link : null,
      windMs: fin('wind_ms'),
      // Fail-safe default: unknown wind ⇒ gated.
      windGated: wg is bool ? wg : true,
      sensorLat: lat,
      sensorLon: lon,
    );
  }

  /// Parse one UDP JSON WIND observation. Never throws.
  ///
  ///   {"type":"sensor_obs","obs":"WIND","sensor":"anem_1",
  ///    "wind_ms":4.2,"gust_ms":6.1,"t":..}
  static WindParseResult parseWindUdpJson(Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    final now = receivedAt ?? DateTime.now();
    try {
      return WindParseResult(_parseWindInner(j, now), null);
    } catch (e) {
      return WindParseResult(null, 'unparseable WIND sensor_obs JSON ($e)');
    }
  }

  static WindObservation? _parseWindInner(
      Map<String, dynamic> j, DateTime now) {
    if ('${j['type']}' != 'sensor_obs') return null;
    if ('${j['obs']}'.toUpperCase() != 'WIND') return null;
    final id = _id('${j['sensor'] ?? ''}');
    if (id.isEmpty) return null;
    final w = j['wind_ms'];
    if (w is! num || !w.isFinite || w < 0 || w > 150) return null;

    DateTime ts = now;
    final t = j['t'];
    if (t is num && t.isFinite && t > 946684800 && t < 4102444800) {
      ts = DateTime.fromMillisecondsSinceEpoch((t * 1000).round(),
          isUtc: true);
    }
    double? lat, lon;
    final la = j['lat'];
    final lo = j['lon'];
    if (la is num && lo is num && la.isFinite && lo.isFinite) {
      if (la.abs() <= 90 && lo.abs() <= 180 && (la != 0 || lo != 0)) {
        lat = la.toDouble();
        lon = lo.toDouble();
      }
    }
    final g = j['gust_ms'];
    return WindObservation(
      sensorId: id,
      timestamp: ts,
      windMs: w.toDouble(),
      gustMs: g is num && g.isFinite ? g.toDouble() : null,
      sensorLat: lat,
      sensorLon: lon,
    );
  }

  /// Parse one UART WIND line: `WIND <name> <wind_ms> [gust_ms]`.
  /// Never throws.
  static WindParseResult parseWindLine(String line, {DateTime? at}) {
    final now = at ?? DateTime.now();
    try {
      final t = line.trim();
      final parts = t.split(RegExp(r'\s+'));
      if (parts.length < 3 || parts[0].toUpperCase() != 'WIND') {
        return const WindParseResult(null, null);
      }
      final id = _id(parts[1]);
      final w = _finite(parts[2]);
      if (id.isEmpty || w == null || w < 0 || w > 150) {
        return WindParseResult(
            null, 'unparseable WIND line: "$t"');
      }
      double? gust;
      if (parts.length >= 4) {
        gust = _finite(parts[3]);
        if (gust == null) {
          return WindParseResult(null, 'unparseable WIND line: "$t"');
        }
      }
      return WindParseResult(
        WindObservation(
            sensorId: id, timestamp: now, windMs: w, gustMs: gust),
        null,
      );
    } catch (e) {
      return WindParseResult(null, 'unparseable WIND line ($e)');
    }
  }

  /// Parse one UDP JSON VOXL POSE observation. Never throws.
  ///
  ///   {"type":"sensor_obs","obs":"POSE","sensor":"voxl2_starling",
  ///    "x_m":12.4,"y_m":-3.1,"z_m":8.0,"heading_deg":137.0,
  ///    "speed_mps":2.3,"quality":0.85,"state":"OK","t":..}
  ///
  /// x/y/z are REQUIRED and finite. `quality` defaults 0.0 when
  /// missing (fail-safe: never usable) and `state` defaults FAILED
  /// when unknown/missing — a pose with state != OK or quality <
  /// 0.5 is still a VALID parse; usability is decided by the
  /// consumer, not the parser.
  static VoxlPoseParseResult parseVoxlPoseUdpJson(Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    final now = receivedAt ?? DateTime.now();
    try {
      return VoxlPoseParseResult(_parseVoxlPoseInner(j, now), null);
    } catch (e) {
      return VoxlPoseParseResult(
          null, 'unparseable POSE sensor_obs JSON ($e)');
    }
  }

  static VoxlPoseObservation? _parseVoxlPoseInner(
      Map<String, dynamic> j, DateTime now) {
    if ('${j['type']}' != 'sensor_obs') return null;
    if ('${j['obs']}'.toUpperCase() != 'POSE') return null;
    final id = _id('${j['sensor'] ?? ''}');
    if (id.isEmpty) return null;
    double? fin(String k) {
      final v = j[k];
      return v is num && v.isFinite ? v.toDouble() : null;
    }

    final x = fin('x_m');
    final y = fin('y_m');
    final z = fin('z_m');
    if (x == null || y == null || z == null) return null;
    final h = fin('heading_deg');
    final speed = fin('speed_mps');
    final q = fin('quality');
    final stateRaw = '${j['state'] ?? ''}'.toUpperCase();
    final state = switch (stateRaw) {
      'OK' => VoxlVioState.ok,
      'INITIALIZING' => VoxlVioState.initializing,
      // Unknown/missing state: fail-safe to failed (never usable).
      _ => VoxlVioState.failed,
    };
    final ll = _parseLatLon(j);
    return VoxlPoseObservation(
      sensorId: id,
      timestamp: _parseTs(j, now),
      xM: x,
      yM: y,
      zM: z,
      headingDeg: h == null ? null : h % 360,
      speedMps: speed != null && speed >= 0 ? speed : null,
      quality: q == null ? 0.0 : q.clamp(0.0, 1.0).toDouble(),
      state: state,
      sensorLat: ll.$1,
      sensorLon: ll.$2,
    );
  }

  /// Parse one UDP JSON VOXL_STATUS observation. Never throws.
  ///
  ///   {"type":"sensor_obs","obs":"VOXL_STATUS","sensor":"voxl2_starling",
  ///    "cameras":["hires_small_color"],"tflite_running":true,
  ///    "model":"yolov11n","sdk":"1.8.1","t":..}
  ///
  /// Only the sensor id is required; everything else defaults
  /// fail-safe (no cameras, tflite not running, no model/sdk).
  static VoxlStatusParseResult parseVoxlStatusUdpJson(
      Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    final now = receivedAt ?? DateTime.now();
    try {
      return VoxlStatusParseResult(_parseVoxlStatusInner(j, now), null);
    } catch (e) {
      return VoxlStatusParseResult(
          null, 'unparseable VOXL_STATUS sensor_obs JSON ($e)');
    }
  }

  static VoxlStatusObservation? _parseVoxlStatusInner(
      Map<String, dynamic> j, DateTime now) {
    if ('${j['type']}' != 'sensor_obs') return null;
    if ('${j['obs']}'.toUpperCase() != 'VOXL_STATUS') return null;
    final id = _id('${j['sensor'] ?? ''}');
    if (id.isEmpty) return null;
    final cams = <String>[];
    final rawCams = j['cameras'];
    if (rawCams is List) {
      for (final c in rawCams) {
        if (c is String) {
          final s = _label(c);
          if (s.isNotEmpty) cams.add(s);
        }
      }
    }
    final running = j['tflite_running'];
    final model = j['model'];
    final sdk = j['sdk'];
    return VoxlStatusObservation(
      sensorId: id,
      timestamp: _parseTs(j, now),
      cameras: cams,
      tfliteRunning: running is bool ? running : false,
      model: model is String && model.trim().isNotEmpty
          ? _label(model)
          : null,
      sdk: sdk is String && sdk.trim().isNotEmpty ? _label(sdk) : null,
    );
  }

  /// Parse one `sensor_announce` registration datagram. Never throws.
  ///
  ///   {"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling",
  ///    "model":"Starling 2 Max","cameras":["hires_small_color"],
  ///    "sdk":"1.8.1","t":..}
  ///
  /// Returns null for anything that is not a well-formed VOXL
  /// announce — the caller drops it silently, never counts it
  /// malformed. Other `kind` values are ignored (future sensors
  /// announce the same way).
  static VoxlAnnounceObservation? parseVoxlAnnounceJson(
      Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    final now = receivedAt ?? DateTime.now();
    try {
      return _parseVoxlAnnounceInner(j, now);
    } catch (_) {
      return null;
    }
  }

  static VoxlAnnounceObservation? _parseVoxlAnnounceInner(
      Map<String, dynamic> j, DateTime now) {
    if ('${j['type']}' != 'sensor_announce') return null;
    if ('${j['kind'] ?? ''}'.toLowerCase() != 'voxl') return null;
    final id = _id('${j['sensor'] ?? ''}');
    if (id.isEmpty) return null;
    final cams = <String>[];
    final rawCams = j['cameras'];
    if (rawCams is List) {
      for (final c in rawCams) {
        if (c is String) {
          final s = _label(c);
          if (s.isNotEmpty) cams.add(s);
        }
      }
    }
    final model = j['model'];
    final sdk = j['sdk'];
    return VoxlAnnounceObservation(
      sensorId: id,
      timestamp: _parseTs(j, now),
      model: model is String && model.trim().isNotEmpty
          ? _label(model)
          : null,
      cameras: cams,
      sdk: sdk is String && sdk.trim().isNotEmpty ? _label(sdk) : null,
    );
  }


  /// Parse MARKER_STATUS. Never throws; null when not well-formed.
  static MarkerStatusObservation? parseMarkerStatusJson(
      Map<String, dynamic> j, {DateTime? receivedAt}) {
    final now = receivedAt ?? DateTime.now();
    try {
      if ('${j['type']}' != 'sensor_obs') return null;
      if ('${j['obs']}'.toUpperCase() != 'MARKER_STATUS') return null;
      final id = _id('${j['sensor'] ?? ''}');
      if (id.isEmpty) return null;
      double? fin(String k) { final v = j[k];
        return v is num && v.isFinite ? v.toDouble() : null; }
      final ll = _parseLatLon(j);
      final st = '${j['state'] ?? ''}'.toUpperCase();
      return MarkerStatusObservation(
        sensorId: id, timestamp: _parseTs(j, now),
        state: const {'PERCHED_OR_HOVER','SETTLING','MOVING','NO_POSITION'}.contains(st) ? st : 'NO_POSITION',
        baselineValid: j['baseline_valid'] == true && st == 'PERCHED_OR_HOVER',
        lat: ll.$1, lon: ll.$2, altM: fin('alt_m'),
        headingDeg: fin('heading_deg'), speedMps: fin('speed_mps'),
        posSource: j['pos_source'] is String ? _label(j['pos_source'] as String) : null,
        posAgeS: fin('pos_age_s'));
    } catch (_) { return null; }
  }

  /// Marker announce id, or null. Never throws.
  static String? parseMarkerAnnounceId(Map<String, dynamic> j) {
    if ('${j['type']}' != 'sensor_announce') return null;
    if ('${j['kind'] ?? ''}'.toLowerCase() != 'marker') return null;
    final id = _id('${j['sensor'] ?? ''}');
    return id.isEmpty ? null : id;
  }

  /// Shared `t` handling (unix seconds; receive time when absent or
  /// insane). Same rule as the per-verb parsers above.
  static DateTime _parseTs(Map<String, dynamic> j, DateTime now) {
    final t = j['t'];
    if (t is num && t.isFinite && t > 946684800 && t < 4102444800) {
      return DateTime.fromMillisecondsSinceEpoch((t * 1000).round(),
          isUtc: true);
    }
    return now;
  }

  /// Shared lat/lon handling (sensor position; `0,0` rejected).
  static (double?, double?) _parseLatLon(Map<String, dynamic> j) {
    final la = j['lat'];
    final lo = j['lon'];
    if (la is num && lo is num && la.isFinite && lo.isFinite) {
      if (la.abs() <= 90 && lo.abs() <= 180 && (la != 0 || lo != 0)) {
        return (la.toDouble(), lo.toDouble());
      }
    }
    return (null, null);
  }

  /// Sanitize a model label / camera / model name: trimmed, control
  /// characters stripped, max 48 chars. A label is a label, never an
  /// identity claim — but it still must not carry control bytes.
  static String _label(String s) {
    final t = s.trim().replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '');
    if (t.length > 48) return t.substring(0, 48);
    return t;
  }

  static String _id(String s) {
    final t = s.trim();
    if (t.length > 48) return t.substring(0, 48);
    return t;
  }

  static double? _finite(String s) {
    final v = double.tryParse(s.trim());
    return (v != null && v.isFinite) ? v : null;
  }

  /// Booleans, lenient: true/false, 1/0, "true"/"false". Missing or
  /// anything else = false (no trip reported).
  static bool _bool(dynamic v) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) return v.toLowerCase() == 'true' || v == '1';
    return false;
  }

  static String _n(double? v) {
    if (v == null || !v.isFinite) return '0';
    return v.toStringAsFixed(v.abs() < 1000 && v != v.roundToDouble()
        ? 2
        : 0);
  }
}
