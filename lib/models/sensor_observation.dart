/// Universal sensor observation model — "if it can sense something, it
/// feeds Outride."
///
/// A [SensorObservation] is one timestamped measurement from any
/// non-RF-tripwire sensor: lidar / time-of-flight / ultrasonic range,
/// acoustic-array bearing, acoustic spectrum, PIR / break-beam binary,
/// generic RF-energy-like level, or camera motion.
///
/// Design rules (load-bearing, do not weaken):
/// 1. The RF tripwire is the detection authority. Observations are
///    CORROBORATION ONLY — see [Corroboration]. There is deliberately
///    no veto/suppress pathway anywhere in this model.
/// 2. Every field is honest about units and provenance. Estimates are
///    labeled estimates; absence of data is null, never zero-filled.
/// 3. ZMeta export ([toZMetaPayload]) maps each type to a modality that
///    actually fits. Types with no honest modality return null and stay
///    local — never invent a modality.
library;

import 'dart:math' as math;

import 'tracking.dart';

/// The seven observation types on the Outride sensor bus.
enum SensorObsType {
  /// Lidar / time-of-flight / ultrasonic: distance (+ optional angle).
  range,

  /// Acoustic array: direction of arrival + confidence.
  bearing,

  /// Acoustic: frequency-bin magnitudes (blade-pass tones live here).
  spectrum,

  /// PIR / break-beam: triggered or not.
  binary,

  /// Generic RSSI-like level (the existing `SENSOR <name> <rssi_dbm>`).
  energy,

  /// Camera motion event: zone/label (+ optional local snapshot ref).
  motion,

  /// VOXL / Modal AI object detection: model label + confidence +
  /// bearing (absolute when the drone's heading is known, else
  /// relative to the nose) + camera. Range is null in v1 — never
  /// estimated from box size. A model label is a label, never an
  /// identification; DETECT stays local-only (see [toZMetaPayload]).
  detect,
}

/// Upgrade-only corroboration verdict for one observation against one
/// track.
///
/// There is deliberately NO veto/suppress field. A sensor can raise the
/// displayed confidence of a track that independent RF evidence already
/// supports; it can never cancel, hide, or downgrade a detection.
/// The constructor asserts [boost] is non-negative — any path that
/// tried to express "this sensor says nothing is here" as a negative
/// number fails loudly in tests.
///
/// [quality] is the geometry-alignment channel (0..1): how well the
/// observation lined up with the track, independent of how strong the
/// evidence is. The gated merger (see confidence_merger.dart) uses it
/// as part of the reliability weight w_s — the AV-FDTI lesson is that a
/// misaligned modality must contribute ~nothing, not a degraded
/// average. [Corroboration.none] carries quality 0 ("no opinion").
class Corroboration {
  const Corroboration({required this.boost, this.quality = 1.0, this.note = ''})
      : assert(boost >= 0, 'corroboration is upgrade-only: boost >= 0'),
        assert(quality >= 0 && quality <= 1,
            'alignment quality is a 0..1 weight');

  /// 0 = no opinion. >0 = this observation supports the track.
  /// Capped by producers; the merger caps the total (see spec).
  final double boost;

  /// 0..1 alignment quality feeding the merger's reliability gate.
  final double quality;

  /// Human-readable why, shown in the evidence view.
  final String note;

  static const none = Corroboration(boost: 0, quality: 0);
}

/// One typed measurement from any sensor on the bus.
class SensorObservation {
  const SensorObservation({
    required this.type,
    required this.sensorId,
    required this.timestamp,
    this.sensorLat,
    this.sensorLon,
    // RANGE
    this.distanceM,
    this.angleDeg,
    // BEARING
    this.bearingDeg,
    this.confidence = 0.0,
    // SPECTRUM
    this.freqHz = const [],
    this.magnitudes = const [],
    // BINARY
    this.triggered,
    // ENERGY
    this.levelDb,
    // MOTION
    this.zone,
    this.zoneLabel,
    this.snapshotRef,
    // DETECT
    this.detectLabel,
    this.bearingRelDeg,
    this.detectCam,
    // Provenance: true when the observation arrived over an
    // unauthenticated link (the LR20 bridge's `trust: "untrusted"`).
    // Untrusted observations still corroborate (upgrade-only, capped)
    // but NEVER drive the tripwire: GenericSensorDriver emits no
    // virtual LinkSample for them, and the fleet re-share carries
    // the flag so peers can't mistake them for trusted local sensors.
    this.untrusted = false,
  });

  final SensorObsType type;
  final String sensorId;
  final DateTime timestamp;

  /// WGS-84 position of the SENSOR (not the target). Null = unknown;
  /// never zero-filled (a null island fix is a lie).
  final double? sensorLat;
  final double? sensorLon;

  // --- RANGE ---
  /// Meters to the detected surface. Null when the sensor reports
  /// "no return" (max range / no echo) — absence, not zero.
  final double? distanceM;

  /// Degrees clockwise from north of the measurement axis, when the
  /// sensor is directional (scanning lidar). Null = omnidirectional /
  /// unknown axis.
  final double? angleDeg;

  // --- BEARING ---
  /// Degrees clockwise from north of the acoustic arrival bearing.
  final double? bearingDeg;

  /// 0..1 array confidence in the bearing. Estimate.
  final double confidence;

  // --- SPECTRUM ---
  /// Parallel arrays: bin center Hz → magnitude (linear, sensor units).
  final List<double> freqHz;
  final List<double> magnitudes;

  // --- BINARY ---
  final bool? triggered;

  // --- ENERGY ---
  /// RSSI-like level in dBm-ish sensor units. Deltas matter, not
  /// absolutes — same contract as LinkSample.snr.
  final double? levelDb;

  // --- MOTION ---
  /// Camera zone identifier ("3", "north-fence", ...).
  final String? zone;

  /// Human label for the zone, if the camera provides one.
  final String? zoneLabel;

  /// LOCAL reference to a pulled snapshot (file path / cache key).
  /// The image itself is never shipped to ZMeta or off-device.
  final String? snapshotRef;

  // --- DETECT ---
  /// Model class label (e.g. COCO `person`, `car`) from the VOXL
  /// tflite model. A LABEL, never an identification — the UI shows
  /// it as `MODEL: <label>`.
  final String? detectLabel;

  /// Bearing relative to the drone's forward axis, degrees
  /// (-180..180; positive = right/starboard). Present whenever a
  /// box is present; lets the team use the detection even before
  /// the drone's heading is known.
  final double? bearingRelDeg;

  /// Camera pipe name the detection came from (e.g.
  /// `hires_small_color`).
  final String? detectCam;

  /// True when this observation arrived over an unauthenticated
  /// link (raw LoRa via the LR20 bridge, no encryption). Trusted
  /// by default: the UART path is a local wired feed, and a UDP
  /// datagram with no `trust` field predates the flag.
  final bool untrusted;

  /// Strongest spectral peak, or null when no bins / all flat.
  ({double hz, double mag})? get spectralPeak {
    if (freqHz.isEmpty || magnitudes.isEmpty) return null;
    var best = 0;
    for (var i = 1; i < magnitudes.length && i < freqHz.length; i++) {
      if (magnitudes[i] > magnitudes[best]) best = i;
    }
    return (hz: freqHz[best], mag: magnitudes[best]);
  }

  /// Upgrade-only corroboration of [track].
  ///
  /// [sensorX]/[sensorY] is the sensor's field-local position in meters
  /// (x east, y north — the caller converts from lat/lon with the
  /// app's GPS origin; this model stays projection-free).
  ///
  /// [sensorHeadingDeg] is the sensor platform's heading, clockwise
  /// from north, when the caller knows it. Only the DETECT case
  /// uses it: it resolves a nose-relative bearing into an absolute
  /// one when the bridge could not (no heading on the board).
  ///
  /// Returns [Corroboration.none] ("no opinion") whenever the geometry
  /// doesn't line up OR the inputs are missing — silence is the safe
  /// default. Never negative. Never a veto.
  ///
  /// Trust cap (review fix): an UNTRUSTED observation corroborates
  /// at most +0.10, whatever its type — RANGE could otherwise reach
  /// +0.25, BEARING +0.20, MOTION +0.15, DETECT +0.15 from a spoofed
  /// LoRa report. The cap lives here, in [corroborationFor], the
  /// single choke point every caller (app merger, tests) goes
  /// through; BINARY is already +0.10 so it is unaffected.
  Corroboration corroborationFor(
    TrackEstimate track, {
    required double sensorX,
    required double sensorY,
    double? sensorHeadingDeg,
  }) {
    final c = _corroborationForUncapped(track,
        sensorX: sensorX,
        sensorY: sensorY,
        sensorHeadingDeg: sensorHeadingDeg);
    if (!untrusted || c.boost <= 0.10) return c;
    return Corroboration(
      boost: 0.10,
      quality: c.quality,
      note: '${c.note} (untrusted: capped at +0.10)',
    );
  }

  Corroboration _corroborationForUncapped(
    TrackEstimate track, {
    required double sensorX,
    required double sensorY,
    double? sensorHeadingDeg,
  }) {
    switch (type) {
      case SensorObsType.range:
        final d = distanceM;
        if (d == null || !d.isFinite || d <= 0) return Corroboration.none;
        final dx = track.x - sensorX;
        final dy = track.y - sensorY;
        final trackDist = _hypot(dx, dy);
        // Tolerance: lidar-class sensors are ~cm-accurate; the TRACK is
        // the coarse one (±10 m class). Judge by track-grade tolerance.
        const tol = 12.0;
        if ((trackDist - d).abs() > tol) return Corroboration.none;
        if (angleDeg != null) {
          final trackAngle = _bearingDeg(dx, dy);
          var diff = (trackAngle - angleDeg!).abs() % 360;
          if (diff > 180) diff = 360 - diff;
          if (diff > 20) return Corroboration.none;
        }
        final closeness = 1 - ((trackDist - d).abs() / tol).clamp(0.0, 1.0);
        return Corroboration(
          boost: 0.05 + 0.20 * closeness,
          quality: closeness,
          note: 'RANGE ${d.toStringAsFixed(1)} m matches track '
              '(${trackDist.toStringAsFixed(0)} m from sensor)',
        );

      case SensorObsType.bearing:
        final b = bearingDeg;
        if (b == null || !b.isFinite) return Corroboration.none;
        final dx = track.x - sensorX;
        final dy = track.y - sensorY;
        if (_hypot(dx, dy) < 1.0) return Corroboration.none;
        final trackAngle = _bearingDeg(dx, dy);
        var diff = (trackAngle - b).abs() % 360;
        if (diff > 180) diff = 360 - diff;
        // Acoustic arrays are ±10–20° honest instruments; allow that.
        if (diff > 25) return Corroboration.none;
        final align = 1 - (diff / 25).clamp(0.0, 1.0);
        return Corroboration(
          boost: (0.05 + 0.15 * align) * confidence.clamp(0.0, 1.0),
          quality: align,
          note: 'Acoustic bearing ${b.toStringAsFixed(0)}° aligns with '
              'track (Δ${diff.toStringAsFixed(0)}°)',
        );

      case SensorObsType.spectrum:
        // Spectrum alone is context, not corroboration: a tonal peak
        // says "rotating machinery nearby", not "this track".
        // Surfaced in the evidence view + ZMeta; boost stays 0.
        return Corroboration.none;

      case SensorObsType.binary:
        if (triggered != true) return Corroboration.none;
        // PIR-class: ~10 m nominal radius. Crude, documented.
        if (_hypot(track.x - sensorX, track.y - sensorY) > 12.0) {
          return Corroboration.none;
        }
        return const Corroboration(
          boost: 0.10,
          quality: 1.0, // trigger inside the radius is inherently aligned
          note: 'PIR trigger near track',
        );

      case SensorObsType.energy:
        // Energy already drives the tripwire via virtual links (see
        // generic_sensor_driver.dart); double-counting it here would
        // inflate confidence from one measurement.
        return Corroboration.none;

      case SensorObsType.motion:
        // Camera motion near the track upgrades the displayed
        // confidence. It NEVER vetoes: absence of a motion event means
        // nothing (occlusion, night, facing away). The camera's facing
        // is unknown, so the gate is a generous 500 m around the
        // camera position — enough to reject cross-map coincidence
        // without pretending to know the field of view.
        if (_hypot(track.x - sensorX, track.y - sensorY) > 500.0) {
          return Corroboration.none;
        }
        return const Corroboration(
          boost: 0.15,
          quality: 1.0, // inside the 500 m gate; the camera's facing is
          // unknown, so alignment is binary, not graded
          note: 'Camera motion near track',
        );

      case SensorObsType.detect:
        // VOXL object detection (voxl_integration_spec.md §7.2):
        // upgrade-only, bearing gate Δ ≤ 25° (same tolerance as
        // acoustic bearing) around the drone-to-track bearing,
        // scaled by the model's detection confidence, max ~0.15.
        // The absolute bearing comes from the bridge when it knew
        // the drone's heading; otherwise the nose-relative bearing
        // is resolved here against the caller-supplied heading.
        // Bearings are ESTIMATES from camera geometry (pinhole
        // approximation, no lens correction in v1). The RANGE
        // distance gate applies ONLY when dist_m is present (null
        // in v1 — never estimated from box size). No usable pose
        // means the caller never calls this with a real sensor
        // position; a degenerate input here still returns none.
        double? b = bearingDeg;
        final rel = bearingRelDeg;
        final h = sensorHeadingDeg;
        if ((b == null || !b.isFinite) && rel != null && h != null) {
          if (rel.isFinite && h.isFinite) b = (h + rel) % 360;
        }
        if (b == null || !b.isFinite) return Corroboration.none;
        final dx = track.x - sensorX;
        final dy = track.y - sensorY;
        if (_hypot(dx, dy) < 1.0) return Corroboration.none;
        final trackAngle = _bearingDeg(dx, dy);
        var diff = (trackAngle - b).abs() % 360;
        if (diff > 180) diff = 360 - diff;
        // Same ±25° tolerance as the acoustic bearing gate: the
        // box-center bearing is a pinhole estimate.
        if (diff > 25) return Corroboration.none;
        final align = 1 - (diff / 25).clamp(0.0, 1.0);
        final d = distanceM;
        if (d != null) {
          if (!d.isFinite || d <= 0) return Corroboration.none;
          final trackDist = _hypot(dx, dy);
          if ((trackDist - d).abs() > 12.0) return Corroboration.none;
        }
        final label = detectLabel ?? 'unknown';
        final cam = detectCam ?? 'unknown camera';
        return Corroboration(
          boost: (0.05 + 0.10 * align) * confidence.clamp(0.0, 1.0),
          quality: align,
          // Source-named, not hardcoded VOXL: EUD cameras emit
          // DETECT too (Dec 15 2026) and must not read as VOXL.
          note: 'DETECT MODEL ($sensorId): $label ($cam) bearing '
              '${b.toStringAsFixed(0)}° aligns with track '
              '(Δ${diff.toStringAsFixed(0)}°)',
        );
    }
  }

  /// ZMeta observation *payload* for this observation, or null when no
  /// ZMeta modality honestly fits.
  ///
  /// Returns ONLY the payload object ({modality, features, ...}).
  /// SEAM: at merge, zmeta_adapter.dart wraps this in the envelope
  /// (zmeta_version/event/source/profile/lineage/timing_quality) and
  /// emits it through the existing ZMetaEmitter. The adapter MUST NOT
  /// invent fields the payload doesn't carry.
  ///
  /// Modality mapping (checked against zmeta-spec; never invented):
  /// - MOTION → EO (camera is electro-optical; snapshot_ref is a LOCAL
  ///   reference — the image is never shipped). The EO arm has no
  ///   required features and bans class_name/confidence/classification/
  ///   label — all avoided here.
  /// - BEARING/SPECTRUM → null. The 1.1.0 ACOUSTIC arm REQUIRES
  ///   center_freq_hz plus a level (spl_db, or pressure_pa with
  ///   pressure_statistic). A bearing is a direction with no level;
  ///   spectrum bins are uncalibrated magnitudes, not a sound
  ///   pressure. Fabricating a level would be exactly the kind of lie
  ///   the schema guards against. Both stay local-only: map overlay
  ///   + corroboration, never exported.
  /// - RANGE/BINARY/ENERGY → null. There is no LIDAR/PIR modality and
  ///   shoehorning them into EO/IR would misstate the measurement.
  /// - DETECT → null. The EO arm bans class_name/confidence/
  ///   classification/label — a model label must never be exported
  ///   as a classification. DETECT stays local-only: map overlay +
  ///   corroboration, never exported.
  Map<String, dynamic>? toZMetaPayload() {
    switch (type) {
      case SensorObsType.motion:
        return {
          'modality': 'EO',
          'features': {
            'outride_obs_type': 'MOTION',
            'camera_id': sensorId,
            if (zone != null) 'zone': zone,
            if (zoneLabel != null) 'zone_label': zoneLabel,
            // Local-only reference. The frame never leaves the device.
            if (snapshotRef != null) 'snapshot_ref': snapshotRef,
          },
        };
      case SensorObsType.bearing:
      case SensorObsType.spectrum:
      case SensorObsType.range:
      case SensorObsType.binary:
      case SensorObsType.energy:
      case SensorObsType.detect:
        return null;
    }
  }

  static double _hypot(double x, double y) => math.sqrt(x * x + y * y);

  /// Degrees clockwise from north for a field-local (x east, y north)
  /// offset.
  static double _bearingDeg(double dx, double dy) {
    var deg = math.atan2(dx, dy) * 180 / math.pi;
    if (deg < 0) deg += 360;
    return deg;
  }
}
