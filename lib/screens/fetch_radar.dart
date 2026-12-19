/// Fetch radar scope — detections around the ball, honestly drawn.
///
/// HONEST GEOMETRY (the whole point of this view): the ball's five
/// tripwires report PRESENCE near the ball. None of them reports a
/// direction, and none reports a range (single LD2420 OT1 pin, one
/// mic, BLE/Wi-Fi RSSI jumps, accel). Context dots' place around
/// the ring encodes WHICH SENSOR fired — never where a person is.
/// The fused green point sits at front-sector centre (wedge drawn,
/// angle never fabricated from omni sensors) and moves radially
/// approx with signal strength/variance, labelled approx.
///
/// The one true-geometry element: OTHER Fetch balls with a GPS fix,
/// plotted green at their real bearing from the primary ball (log
/// bearing, edge-clamped past the 8 m scope, distance labelled).
///
/// MULTI-DOT (Dec 16, 2026): one dot per distinct detection the
/// data supports — each distinct tripping BLE/Wi-Fi transmitter
/// gets its own labelled dot (spread around its channel slot;
/// angle still encodes channel, never direction), and the card
/// carries the fused people-count estimate with confidence and
/// source (fetch_people_estimate.dart). Where the wire supports
/// no distinct count, it falls back to one dot per trip channel,
/// exactly as before. The mmWave dot is corroboration, not an
/// extra person on top of the radio dots.
///
/// Wording: "possible people" at most, never identity, never
/// enemy/friendly. The operator decides what a detection is.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/fetch_event.dart';
import '../services/fetch_driver.dart';
import '../services/fetch_map_marker.dart';
import '../services/fetch_people_estimate.dart';
import '../theme.dart';

/// Estimate/count window. Dots themselves expire much sooner
/// (below) so nothing stale stays on the scope.
const Duration fetchRadarWindow = Duration(minutes: 2);

/// Track coast/fade (Jeremy, Dec 16: dots fade/disappear when
/// nothing is there, no stale staying): a physical dot fades to
/// zero and is dropped this long after its last trip; radio
/// background dots get a little longer. Continuous trips keep
/// refreshing age, so a present person never fades out.
const Duration fetchRadarPhysicalMaxAge = Duration(seconds: 20);
const Duration fetchRadarRadioMaxAge = Duration(seconds: 30);

/// Scope radius in metres. Rings: 2 / 5 / 10 / 15 m (Jeremy,
/// Dec 16). The LD2420 zone bound stays 8 m in the estimate;
/// radio RSSI estimates can legitimately sit in the outer rings.
const double fetchRadarMaxM = 15.0;

/// One detection dot: a trip channel, or one distinct transmitter
/// on a radio channel ([slotIndex] of [slotCount] on that channel).
class FetchRadarBlip {
  const FetchRadarBlip({
    required this.sensor,
    required this.at,
    required this.age,
    required this.label,
    required this.estDistanceM,
    required this.estMaxM,
    required this.estSource,
    this.slotIndex = 0,
    this.slotCount = 1,
    this.prominent = false,
    this.trailFracs = const [],
    this.displayDistanceM,
    this.angleOverride,
    this.trailPoints = const [],
    this.confidence = 1.0,
  });

  /// Generic detection confidence 0..1 (confidence-thresholding
  /// idea, no YOLO): sensor base rate, corroboration bonus,
  /// age decay. Display/icon layers threshold on this so stale
  /// low-confidence icons do not sit on the scope; the people
  /// estimate itself is computed separately and unchanged.
  final double confidence;

  /// Fresh physical movement (mmWave/mic trip < 15 s): drawn big
  /// and full-strength. Everything else is context, drawn small
  /// and dim so stale/static clutter never competes with the
  /// moving person (Jeremy, Dec 16: stuck dots bottom-left).
  final bool prominent;

  /// Smoothed past radius fractions, newest first — the fading
  /// trail behind a moving dot so motion reads as motion.
  final List<double> trailFracs;

  /// Approximate display distance for the fused point when no
  /// measured range exists: derived from signal strength /
  /// variance / corroboration mix (see _fusedSeries). This moves
  /// the dot as the person moves; it is NOT a measured range, so
  /// [estDistanceM] stays null and the label says approx.
  final double? displayDistanceM;

  /// Fused-point angle inside the front sector (radians), from
  /// the corroboration mix. Null = channel slot angle.
  final double? angleOverride;

  /// Past fused positions (angle, radiusFrac), newest first.
  /// The blip head IS the newest trail point — the green dot
  /// follows the trail, never sits parked off it.
  final List<({double angle, double frac})> trailPoints;

  final FetchTripSensor sensor;
  final DateTime at;
  final Duration age;

  /// Honest wording for what this channel can claim.
  final String label;

  /// Estimated distance from the ball in metres, or null when the
  /// sensor cannot support one (mic loudness is not distance).
  final double? estDistanceM;

  /// Upper bound when only a zone is known (mmWave OT1: ≤8 m).
  final double? estMaxM;

  /// Where the estimate came from — shown on screen, always.
  final String estSource;

  /// Position among this channel's dots (0-based) and how many
  /// dots the channel has — spreads multi-dots around the slot.
  final int slotIndex;
  final int slotCount;

  String get estLabel {
    if (estDistanceM == null && displayDistanceM != null) {
      return 'EST ~${displayDistanceM!.round()} M APPROX';
    }
    final d = estDistanceM;
    if (d != null) {
      return d < 1
          ? 'EST ${(d * 100).round()} CM'
          : 'EST ${d.toStringAsFixed(1)} M';
    }
    if (estMaxM != null) return 'EST ≤${estMaxM!.round()} M';
    return 'EST RANGE UNKNOWN';
  }

  /// Radius fraction on the 8 m scope. Unknown range sits on the
  /// rim (labelled unknown); a zone-only estimate sits at its bound
  /// with an uncertainty bar drawn back to the centre.
  double get radiusFrac =>
      ((displayDistanceM ?? estDistanceM ?? estMaxM ?? fetchRadarMaxM) /
              fetchRadarMaxM)
          .clamp(0.06, 1.0);

  /// Draw angle: fused front-sector angle when present.
  double get angle => angleOverride ?? slotAngle;

  /// Ring slot angle (radians, 0 = east, clockwise in screen space).
  /// Encodes the SENSOR CHANNEL only — not a direction to anything.
  /// Multiple dots on one channel fan out around the slot so each
  /// distinct detection is visible; the fan is layout, not bearing.
  double get slotAngle {
    final base = -math.pi / 2 + sensor.index * (2 * math.pi / 5);
    if (slotCount <= 1) return base;
    final step = math.min(0.24, 1.1 / slotCount);
    return base + (slotIndex - (slotCount - 1) / 2) * step;
  }

  /// Prominent (fresh movement) stays near full strength;
  /// context dots fade fast so static clutter recedes.
  double get strength {
    // Fade to zero by expiry — no floor, no stale dot chilling
    // at half strength after the person leaves. Continuous in
    // age (no cliff when prominence flips at 15 s).
    final isRadio =
        sensor == FetchTripSensor.ble || sensor == FetchTripSensor.wifi;
    final maxAge = isRadio ? fetchRadarRadioMaxAge : fetchRadarPhysicalMaxAge;
    final f = 1.0 - age.inMilliseconds / maxAge.inMilliseconds;
    if (f <= 0) return 0;
    return isRadio ? (0.75 * f * f).clamp(0.0, 0.75) : f.clamp(0.0, 1.0);
  }
}

String fetchRadarLabel(FetchTripSensor s) => switch (s) {
      FetchTripSensor.mmwave => 'POSSIBLE PERSON — MOVEMENT NEAR BALL',
      FetchTripSensor.mic => 'SOUND NEAR BALL',
      FetchTripSensor.accel => 'BALL MOVED',
      FetchTripSensor.ble => 'NEW BLE DEVICE NEARBY',
      FetchTripSensor.wifi => 'NEW WI-FI DEVICE NEARBY',
    };

/// Dots for the scope: latest trip per physical channel
/// (accel/mic/mmWave), and per radio channel one dot per distinct
/// tripping transmitter where the data supports a distinct count
/// (ids, count field, or count delta — same breakdown the people
/// estimate uses), else one channel dot. Future-dated events
/// (clock skew beyond a minute) are dropped, never shown fresh.
/// Capped at [fetchRadarMaxDots] radio dots so a crowded RF
/// environment cannot flood the scope; the estimate label still
/// carries the full count.
const int fetchRadarMaxDots = 24;

/// Below this, a blip is not drawn/listed (stale bottom icons
/// cleaned, Jeremy Dec 16). Prominent fresh movement always
/// shows. Data/estimate paths are unaffected.
const double fetchRadarConfidenceThreshold = 0.25;

/// Sensor icons need a little more: an icon sitting at the
/// bottom of the scope must mean something fresh.
const double fetchRadarIconConfidenceThreshold = 0.35;

/// Training-walk calibration (Jeremy solo, circling table,
/// foam on mic, Dec 16 13:08 EST, 149 fused events): mmWave
/// 99% (anchor), mic 72% (strong corroborator even foamed),
/// BLE 20% (periodic), Wi-Fi 2% (rare bonus, never required).
/// Base confidences and fusion weights below follow those
/// measured rates, not equal-channel guesses. One room, one
/// walk: weights are a prior to re-tune, not ground truth.
double fetchRadarConfidence(FetchTripSensor sensor, Duration age,
    {bool corroborated = false}) {
  final base = switch (sensor) {
    FetchTripSensor.mmwave => corroborated ? 0.96 : 0.88,
    FetchTripSensor.accel => 0.75,
    FetchTripSensor.mic => corroborated ? 0.78 : 0.62,
    FetchTripSensor.ble => corroborated ? 0.58 : 0.48,
    // Wi-Fi alone sits below the icon threshold: a 2%-rate
    // channel must not park an icon on the scope by itself.
    FetchTripSensor.wifi => corroborated ? 0.40 : 0.30,
  };
  final isRadio =
      sensor == FetchTripSensor.ble || sensor == FetchTripSensor.wifi;
  final maxAge = isRadio ? fetchRadarRadioMaxAge : fetchRadarPhysicalMaxAge;
  final decay = 1.0 - 0.6 * (age.inMilliseconds / maxAge.inMilliseconds);
  return (base * decay).clamp(0.0, 1.0);
}

/// Non-maximum suppression (generic duplicate-detection math,
/// no YOLO): when two blips from DIFFERENT channels land on
/// essentially the same scope position, keep only the higher-
/// confidence one — one detection, one dot/icon. Distinct
/// transmitters on the same radio channel are never suppressed
/// (clusters are real and zoom exists to separate them).
List<FetchRadarBlip> fetchRadarNonMaxSuppress(List<FetchRadarBlip> blips) {
  final byConf = [...blips]
    ..sort((a, b) => b.confidence.compareTo(a.confidence));
  final kept = <FetchRadarBlip>[];
  for (final b in byConf) {
    // Never suppress the prominent fused possible-person point,
    // and accel (the ball itself, slot = front centre) is not a
    // duplicate of anything near centre. Review blocker Dec 16.
    final dup = !b.prominent &&
        b.sensor != FetchTripSensor.mmwave &&
        kept.any((k) =>
            k.sensor != b.sensor &&
            k.sensor != FetchTripSensor.accel &&
            b.sensor != FetchTripSensor.accel &&
            (k.angle - b.angle).abs() < 0.16 &&
            (k.radiusFrac - b.radiusFrac).abs() < 0.07);
    if (!dup) kept.add(b);
  }
  kept.sort((a, b) => a.age.compareTo(b.age));
  return kept;
}

/// Display filter: confidence threshold, prominent exempt.
List<FetchRadarBlip> fetchRadarVisibleBlips(List<FetchRadarBlip> blips) => [
      for (final b in blips)
        if (b.prominent || b.confidence >= fetchRadarConfidenceThreshold) b,
    ];

/// Ghost/clutter suppression (Jeremy, Dec 16: dot oscillating
/// 2-5 m with nothing there). Sustained mmWave trips with a
/// steady ambient mic (low log-variance, below trip line) and
/// almost no corroborator trips is static clutter — fan/AC/
/// curtain — not a moving person: MTI-style, constant signal is
/// suppressed, change is what counts. A short burst is never
/// suppressed (track-hold: give a real arrival time to prove
/// itself), and any real corroboration/variance breaks it.
bool fetchRadarGhostSuppressed(List<FetchEvent> events, DateTime now,
    {String? ballId}) {
  final recent = [
    for (final e in events)
      if ((ballId == null || e.ballId == ballId) &&
          e.mmwaveTrip &&
          now.difference(e.receivedAt) <= const Duration(seconds: 12) &&
          now.difference(e.receivedAt) >= const Duration(seconds: -60))
        e,
  ];
  if (recent.length < 6) return false;
  final span = recent
      .map((e) => e.receivedAt)
      .reduce((a, b) => a.isAfter(b) ? a : b)
      .difference(recent
          .map((e) => e.receivedAt)
          .reduce((a, b) => a.isBefore(b) ? a : b));
  if (span < const Duration(seconds: 8)) return false;
  // Training walk: a real walking person tripped the mic on
  // 72% of fused events; BLE tripped 20% and Wi-Fi 2% from
  // devices merely being nearby. So only mic corroboration
  // breaks ghost suppression, and at a 25% rate a walking
  // person clears easily while static clutter + a periodic
  // BLE advertiser does not resurrect the ghost dot.
  final micCorroborated = recent.where((e) => e.micTrip).length;
  if (micCorroborated / recent.length >= 0.25) return false;
  final logs = [
    for (final e in recent)
      if (e.micRms != null && e.micRms! > 0) math.log(e.micRms!) / math.ln10,
  ];
  if (logs.length < 6) return false;
  final mean = logs.reduce((a, b) => a + b) / logs.length;
  final variance =
      logs.map((v) => (v - mean) * (v - mean)).reduce((a, b) => a + b) /
          logs.length;
  final std = math.sqrt(variance);
  final sortedRms = [
    for (final e in recent)
      if (e.micRms != null) e.micRms!,
  ]..sort();
  final medianRms = sortedRms[sortedRms.length ~/ 2];
  return std < 0.10 && medianRms < FetchEvent.micTripThreshold;
}

List<FetchRadarBlip> fetchRadarBlips(List<FetchEvent> events, DateTime now,
    {String? ballId}) {
  final sorted = [...events]
    ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
  Duration? ageOf(FetchEvent e) {
    var age = now.difference(e.receivedAt);
    if (age.isNegative) {
      // Bridge clock skew ahead: just-arrived is fresh; far-future
      // stamps are garbage and dropped.
      if (age < const Duration(seconds: -60)) return null;
      age = Duration.zero;
    }
    return age > fetchRadarWindow ? null : age;
  }

  final estimate = estimateFetchPeople(events, now,
      ballId: ballId, window: fetchRadarWindow);
  final out = <FetchRadarBlip>[];

  // Physical channels: latest trip each (they cannot count).
  for (final sensor in [
    FetchTripSensor.accel,
    FetchTripSensor.mic,
    FetchTripSensor.mmwave,
  ]) {
    // Collect this channel's trips in-window, newest first, for
    // distance smoothing + trail (a single noisy estimate must
    // not teleport the dot; the trail shows where it has been).
    final trips = <FetchEvent>[];
    for (final e in sorted) {
      if (ballId != null && e.ballId != ballId) continue;
      if (!e.tripped(sensor)) continue;
      if (ageOf(e) == null) continue;
      trips.add(e);
      if (trips.length >= 12) break;
    }
    if (trips.isEmpty) continue;
    final ghostStatic = sensor == FetchTripSensor.mmwave &&
        fetchRadarGhostSuppressed(events, now, ballId: ballId);
    final e = trips.first;
    final age = ageOf(e)!;
    // Expired: person gone / nothing there — dot disappears.
    if (age > fetchRadarPhysicalMaxAge) continue;
    final est = fetchRadarEstimate(sensor, e);
    // EMA-smooth the distance over recent trips (newest heaviest).
    double? smoothD = est.$1;
    final trail = <double>[];
    if (smoothD != null) {
      // EMA oldest -> newest so the newest reading weighs most
      // (review fix: iterating newest-first time-reversed it).
      final dists = [
        for (final te in trips.reversed)
          if (fetchRadarEstimate(sensor, te).$1 != null)
            fetchRadarEstimate(sensor, te).$1!,
      ];
      var ema = dists.first;
      final emaTrail = <double>[];
      for (final d in dists.skip(1)) {
        emaTrail.add(ema);
        ema = 0.55 * d + 0.45 * ema;
      }
      smoothD = ema;
      trail.addAll([
        for (final v in emaTrail.reversed)
          (v / fetchRadarMaxM).clamp(0.06, 1.0),
      ]);
    }
    // Fused green point follows its trail head: position series
    // from signal strength/variance + corroboration mix.
    final fused = sensor == FetchTripSensor.mmwave
        ? _fusedSeries(sorted, now, ballId: ballId)
        : null;
    out.add(FetchRadarBlip(
      sensor: sensor,
      at: e.receivedAt,
      age: age,
      label: ghostStatic
          ? 'POSSIBLE PERSON — STATIC (clutter or still person, '
              'uncorroborated)'
          : sensor == FetchTripSensor.mmwave
              ? (sorted.any((e) =>
                      (ballId == null || e.ballId == ballId) &&
                      (e.micTrip || e.bleTrip || e.wifiTrip) &&
                      (ageOf(e) ?? const Duration(days: 1)) <=
                          const Duration(seconds: 15))
                  ? 'POSSIBLE PERSON — FUSED POINT (mmWave + corroboration)'
                  : 'POSSIBLE PERSON — mmWave only, uncorroborated')
              : fetchRadarLabel(sensor),
      estDistanceM: smoothD,
      estMaxM: est.$2,
      estSource: fused != null && smoothD == null ? fused.source : est.$3,
      // Measured range wins: proxy never overrides/corrupts it.
      displayDistanceM: smoothD == null ? fused?.distanceM : null,
      angleOverride: fused?.angle,
      trailPoints: fused?.trail ?? const [],
      // Collapse to ONE fused person point: fresh mmWave is the
      // prominent dot; mic/radio dots are dim background context
      // for the same person, not separate people spinning around
      // the scope (Jeremy, Dec 16: 6 dots, one person).
      confidence: ghostStatic
          ? 0.30
          : fetchRadarConfidence(sensor, age,
              corroborated: sensor != FetchTripSensor.accel &&
                  sorted.any((e) =>
                      (ballId == null || e.ballId == ballId) &&
                      (e.micTrip || e.bleTrip || e.wifiTrip) &&
                      (ageOf(e) ?? const Duration(days: 1)) <=
                          const Duration(seconds: 15))),
      prominent: !ghostStatic &&
          age <= const Duration(seconds: 15) &&
          (sensor == FetchTripSensor.mmwave ||
              (sensor == FetchTripSensor.mic &&
                  !sorted.any((e) =>
                      (ballId == null || e.ballId == ballId) &&
                      e.mmwaveTrip &&
                      (ageOf(e) ?? const Duration(days: 1)) <=
                          const Duration(seconds: 15)))),
      trailFracs: trail.take(5).toList(),
    ));
  }

  // Radio channels: one dot per distinct transmitter supported.
  var radioDots = 0;
  for (final channel in [FetchTripSensor.ble, FetchTripSensor.wifi]) {
    final distinct =
        channel == FetchTripSensor.ble ? estimate.ble : estimate.wifi;
    if (distinct.distinct == 0 || distinct.latestTripAt == null) continue;
    // Freshest event tripping this channel carries age + fallback
    // RSSI for dots that have none of their own.
    FetchEvent? latestEvent;
    Duration? latestAge;
    for (final e in sorted) {
      if (ballId != null && e.ballId != ballId) continue;
      if (!e.tripped(channel)) continue;
      final age = ageOf(e);
      if (age == null) continue;
      latestEvent = e;
      latestAge = age;
      break;
    }
    if (latestEvent == null || latestAge == null) continue;
    // Clutter filter: a radio dot whose last trip is stale is
    // a static device sitting there, not a detection — drop it
    // unless fresh mmWave movement corroborates a person now.
    if (latestAge > fetchRadarRadioMaxAge) continue;
    final name = channel == FetchTripSensor.ble ? 'BLE' : 'WI-FI';
    final corroborated = estimate.corroborated;
    final count = math.min(distinct.distinct, fetchRadarMaxDots - radioDots);
    if (count <= 0) break;
    for (var i = 0; i < count; i++) {
      final tx =
          i < distinct.transmitters.length ? distinct.transmitters[i] : null;
      // Per-transmitter RSSI when the wire gave one; else the
      // channel estimate from the latest event (labelled as such
      // by fetchRadarEstimate's source string).
      final est = tx?.rssi != null
          ? fetchRadarEstimate(
              channel,
              FetchEvent(
                receivedAt: latestEvent.receivedAt,
                bleTrip: channel == FetchTripSensor.ble,
                wifiTrip: channel == FetchTripSensor.wifi,
                bleRssi: channel == FetchTripSensor.ble ? tx!.rssi : null,
                wifiRssi: channel == FetchTripSensor.wifi ? tx!.rssi : null,
              ))
          : fetchRadarEstimate(channel, latestEvent);
      final multi = distinct.distinct > 1;
      final txAt = tx?.key != null ? distinct.transmitterAt[tx!.key] : null;
      var txAge = txAt == null ? latestAge : now.difference(txAt);
      if (txAge.isNegative) txAge = Duration.zero;
      // Per-transmitter clutter filter (review): a stale device
      // must not survive just because its channel tripped again.
      if (txAge > fetchRadarRadioMaxAge) continue;
      out.add(FetchRadarBlip(
        sensor: channel,
        at: txAt ?? distinct.latestTripAt!,
        age: txAge,
        label: !multi
            ? fetchRadarLabel(channel)
            : corroborated
                ? '$name DEVICE ${i + 1} OF ${distinct.distinct} (background — fused point is the person estimate)'
                : 'NEW $name DEVICE ${i + 1} OF ${distinct.distinct}',
        estDistanceM: est.$1,
        estMaxM: est.$2,
        estSource: multi ? '${distinct.sourceLabel} · ${est.$3}' : est.$3,
        slotIndex: i,
        slotCount: count,
        confidence:
            fetchRadarConfidence(channel, txAge, corroborated: corroborated),
      ));
    }
    radioDots += count;
  }
  return fetchRadarNonMaxSuppress(out);
}

/// Fused-point position series, oldest -> newest EMA, head =
/// newest point. Tuning ideas adapted (not copied) from classic
/// radar practice as in AERIS-10/PLFM_RADAR (MIT software):
/// CFAR-style adaptive thresholding — mic level is judged
/// against its own rolling median, not a fixed line; MTI-style
/// static suppression — a constant signal holds still instead
/// of jittering, change is what moves the dot; track coasting
/// with fade — handled by blip expiry/strength above.
///
/// Per event approx distance, best evidence first: UART range,
/// else BLE/Wi-Fi RSSI path-loss, else mic strength (louder =
/// nearer, log scale anchored at the 60k trip line) adjusted by
/// CFAR ratio vs rolling median and by how many channels
/// corroborate. Angle: front-sector centre shifted by the
/// corroboration mix (mic leans one side, radio the other),
/// bounded inside the ±60° mmWave cone. Approx by design —
/// Jeremy: approximate is fine, exact is not claimed.
({
  double distanceM,
  double angle,
  String source,
  List<({double angle, double frac})> trail
})? _fusedSeries(List<FetchEvent> sortedNewestFirst, DateTime now,
    {String? ballId}) {
  final events = [
    for (final e in sortedNewestFirst.reversed)
      if ((ballId == null || e.ballId == ballId) &&
          e.mmwaveTrip &&
          now.difference(e.receivedAt) <= fetchRadarPhysicalMaxAge &&
          now.difference(e.receivedAt) >= const Duration(seconds: -60))
        e,
  ];
  if (events.isEmpty) return null;
  final recent =
      events.length > 40 ? events.sublist(events.length - 40) : events;
  double? emaD;
  final rawWindow = <double>[];
  final points = <({double angle, double frac})>[];
  final micHistory = <double>[];
  DateTime? lastAt;
  DateTime? lastProxyAt;
  var source = 'approx from signal strength, inside LD2420 ≤8 m zone '
      '— not a measured range';
  // Front-sector centre only: omni corroboration carries no
  // left/right information, so angle is never fabricated.
  const angle = -math.pi / 2;
  for (final e in recent) {
    // Gap reset: absence is not continuous movement.
    if (lastAt != null &&
        e.receivedAt.difference(lastAt) > const Duration(seconds: 6)) {
      emaD = null;
      rawWindow.clear();
      points.clear();
      micHistory.clear();
    }
    lastAt = e.receivedAt;
    double? d;
    if (e.mmwaveRangeM != null) {
      d = e.mmwaveRangeM; // measured: no proxy adjustment
      source = 'LD2420 UART range gate (±0.7 m gate)';
    } else {
      // Training-weighted proxy fusion (Dec 16 solo walk):
      // mic is the primary distance proxy (72% trip rate,
      // continuous RMS); BLE RSSI (20%, periodic, rough
      // path-loss) only nudges it; Wi-Fi (2%) is a bonus
      // nudge and never sets the distance by itself. Before
      // this, a rare tripping-radio RSSI hijacked the dot
      // away from the mic estimate and made it jump.
      double? micD;
      if (e.micRms != null && e.micRms! > 0) {
        // Log loudness: 20k RMS -> far edge, 200k -> near.
        final t =
            ((math.log(e.micRms!) / math.ln10 - 4.30) / 1.0).clamp(0.0, 1.0);
        micD = 7.6 - 5.4 * t;
        // CFAR-style: level vs rolling median of recent mic.
        if (micHistory.length >= 5) {
          final sortedMic = [...micHistory]..sort();
          final median = sortedMic[sortedMic.length ~/ 2];
          if (median > 0) {
            final ratioLog =
                (math.log(e.micRms! / median) / math.ln10).clamp(-0.5, 0.5);
            micD = micD - ratioLog * 1.0;
          }
        }
      } else if (e.micTrip) {
        micD = 4.5;
      }
      double? radioD(FetchTripSensor ch) {
        final rssi = ch == FetchTripSensor.ble ? e.bleRssi : e.wifiRssi;
        final tripped = ch == FetchTripSensor.ble ? e.bleTrip : e.wifiTrip;
        if (!tripped || rssi == null) return null;
        return math.pow(10, (-59 - rssi) / 25).toDouble().clamp(0.5, 8.0);
      }

      final bleD = radioD(FetchTripSensor.ble);
      final wifiD = radioD(FetchTripSensor.wifi);
      if (micD != null) {
        d = micD;
        source = 'approx from mic strength/variance (training-'
            'weighted: mic primary), inside LD2420 ≤8 m zone '
            '— not a measured range';
        if (bleD != null) {
          d = 0.80 * d + 0.20 * bleD;
          source = 'approx from mic + BLE RSSI blend (mic 80%), '
              'inside LD2420 ≤8 m zone — not a measured range';
        }
        if (wifiD != null) {
          d = 0.90 * d + 0.10 * wifiD;
          source = '$source + Wi-Fi nudge';
        }
      } else if (bleD != null) {
        // No mic signal: BLE alone, shrunk toward zone centre
        // because RSSI path-loss swings 2-3x through walls/body.
        d = 0.60 * bleD + 0.40 * 4.5;
        source = 'approx from BLE RSSI (no mic signal), inside '
            'LD2420 ≤8 m zone — not a measured range';
      } else if (wifiD != null) {
        // Wi-Fi alone (2% in training): heavily shrunk bonus,
        // never a confident jump to its RSSI distance.
        d = 0.25 * wifiD + 0.75 * 4.5;
        source = 'approx: Wi-Fi RSSI only (weak, training 2%), '
            'inside LD2420 ≤8 m zone — not a measured range';
      }
    }
    if (e.micRms != null && e.micRms! > 0) {
      micHistory.add(e.micRms!);
      if (micHistory.length > 20) micHistory.removeAt(0);
    }
    if (d == null) continue; // bare OT1, no signal data: no proxy
    final prevProxyAt = lastProxyAt;
    lastProxyAt = e.receivedAt;
    d = d.clamp(0.8, 8.0);
    // Track smoothing (generic, no YOLO): median-of-3 kills a
    // single-sample spike, then EMA, then a velocity clamp so
    // the dot travels at a believable rate instead of jumping.
    rawWindow.add(d);
    if (rawWindow.length > 3) rawWindow.removeAt(0);
    final sortedRaw = [...rawWindow]..sort();
    final medianD = sortedRaw.length == 2
        ? (sortedRaw[0] + sortedRaw[1]) / 2
        : sortedRaw[sortedRaw.length ~/ 2];
    // Responsiveness follows corroboration (training: mic
    // tripped 72% for a real walker): mic-corroborated track
    // follows faster; mmWave-only coasts slower so clutter
    // jitter does not drag the dot around.
    final alpha = e.micTrip ? 0.35 : 0.20;
    var next = emaD == null ? medianD : alpha * medianD + (1 - alpha) * emaD;
    if (emaD != null && prevProxyAt != null) {
      // Velocity clamp per second, not per event (review):
      // ~2.5 m/s believable travel, scaled by event spacing.
      // (dt was previously computed against the just-updated
      // lastProxyAt, so it was always 0 and the dot was capped
      // at 0.125 m/event regardless of real spacing.)
      final dt = e.receivedAt.difference(prevProxyAt).inMilliseconds / 1000.0;
      final maxStep = 2.5 * dt.clamp(0.05, 2.0);
      next = next.clamp(emaD - maxStep, emaD + maxStep);
    }
    emaD = next;
    points.add((angle: angle, frac: (emaD / fetchRadarMaxM).clamp(0.06, 1.0)));
  }
  if (emaD == null || points.isEmpty || lastProxyAt == null) return null;
  // Stale proxy must not pose as current: if newest trips are
  // bare OT1 and the last signal-bearing event is old, fall back
  // to the honest zone dot.
  if (now.difference(lastProxyAt) > const Duration(seconds: 5) &&
      now.difference(recent.last.receivedAt) <= const Duration(seconds: 5)) {
    return null;
  }
  return (
    distanceM: emaD,
    angle: angle,
    source: source,
    trail: points.reversed.take(9).toList(),
  );
}

/// (distance, zoneMax, source) per channel — honest estimate only:
/// - mmWave with UART range gate: real measured estimate (±0.7 m gate)
/// - mmWave OT1 only (today's wire): inside LD2420 ≤8 m zone, no more
/// - BLE/Wi-Fi with RSSI: rough log-distance path-loss (tx −59 dBm
///   @1 m, exponent 2.5); walls/body easily swing it 2–3×, labelled
/// - mic: loudness ≠ distance without knowing the source → unknown
/// - accel: the ball itself moved → 0 m
(double?, double?, String) fetchRadarEstimate(FetchTripSensor s, FetchEvent e) {
  switch (s) {
    case FetchTripSensor.mmwave:
      final r = e.mmwaveRangeM;
      if (r != null) {
        return (r, null, 'LD2420 UART range gate (±0.7 m gate)');
      }
      return (
        null,
        8.0, // LD2420 rated zone, independent of scope radius
        'LD2420 presence zone only — no range readout on wire yet'
      );
    case FetchTripSensor.ble:
    case FetchTripSensor.wifi:
      final rssi = s == FetchTripSensor.ble ? e.bleRssi : e.wifiRssi;
      if (rssi != null) {
        final d = math.pow(10, (-59 - rssi) / (10 * 2.5)).toDouble();
        return (
          d.clamp(0.3, 60.0),
          null,
          'RSSI path-loss estimate — rough, walls swing it 2–3×'
        );
      }
      return (null, null, 'RSSI jump only — no RSSI value reported');
    case FetchTripSensor.mic:
      return (null, null, 'mic loudness is not distance');
    case FetchTripSensor.accel:
      return (0.0, null, 'the ball itself moved');
  }
}

/// Another ball plotted at real bearing/distance from the primary.
class FetchRadarBall {
  const FetchRadarBall({
    required this.id,
    required this.bearingDeg,
    required this.distanceM,
    required this.meshed,
  });

  final String id;

  /// Null under ~10 m: GPS error dominates, bearing is a guess.
  final double? bearingDeg;
  final double distanceM;
  final bool meshed;

  /// labelled in text; the radius is a scale, not a measurement.
  /// Scope rings are detection metres (8 m max), so a ball farther
  /// than that edge-clamps to the rim at true bearing; its labelled
  /// distance carries the real number.
  double get radiusFrac => (distanceM / fetchRadarMaxM).clamp(0.12, 0.95);
}

/// Green dots for other balls — only when BOTH balls have a real GPS
/// fix and the other ball's report is fresh (same 10 min prune the
/// map markers use). No fix = no dot, never a guessed position.
List<FetchRadarBall> fetchRadarBalls(FetchDriver driver, DateTime now) {
  final primaryId = driver.primaryBallId;
  if (primaryId == null) return const [];
  final p = driver.gpsByBall[primaryId];
  bool fresh(DateTime at) {
    final age = now.difference(at);
    return age <= FetchDriver.maxAge && age >= const Duration(seconds: -60);
  }

  if (p == null ||
      !p.gpsFix ||
      p.lat == null ||
      p.lon == null ||
      !fresh(p.receivedAt)) {
    return const [];
  }
  final out = <FetchRadarBall>[];
  for (final id in driver.ballIds) {
    if (id == primaryId) continue;
    final g = driver.gpsByBall[id];
    if (g == null || !g.gpsFix || g.lat == null || g.lon == null) continue;
    if (!fresh(g.receivedAt)) continue;
    final dist = haversineM(p.lat!, p.lon!, g.lat!, g.lon!);
    // Under ~10 m GPS error dominates bearing; still plot (labelled
    // with distance) but the label carries the honesty.
    out.add(FetchRadarBall(
      id: id,
      bearingDeg:
          dist < 10 ? null : initialBearingDeg(p.lat!, p.lon!, g.lat!, g.lon!),
      distanceM: dist,
      meshed: g.meshed,
    ));
  }
  return out;
}

/// Operator marker geometry: real bearing/distance ball ->
/// operator, only when BOTH have fresh GPS fixes. Null
/// otherwise — heading alone never invents a position.
({double bearingDeg, double distanceM, String label})? fetchRadarOperator(
    FetchDriver driver, DateTime now) {
  final ref = driver.operatorRef;
  final primaryId = driver.primaryBallId;
  if (ref == null || !ref.isFreshAt(now) || !ref.hasPosition) return null;
  if (primaryId == null) return null;
  final p = driver.gpsByBall[primaryId];
  if (p == null || !p.gpsFix || p.lat == null || p.lon == null) return null;
  if (now.difference(p.receivedAt) > const Duration(seconds: 60)) {
    return null; // stale ball fix is not real geometry
  }
  final dist = haversineM(p.lat!, p.lon!, ref.lat!, ref.lon!);
  // Under ~20 m consumer GPS error dominates bearing (same
  // honesty rule as other balls): distance only, no bearing.
  if (dist < 20) return null;
  final bearing = initialBearingDeg(p.lat!, p.lon!, ref.lat!, ref.lon!);
  return (
    bearingDeg: bearing,
    distanceM: dist,
    label: '${ref.label} · operator ${dist.round()} M at '
        '${bearing.round().toString().padLeft(3, '0')}° from ball '
        '(real GPS geometry, both ends)',
  );
}

/// Sector directionality from a connected device, honestly:
/// placement heading (operator aimed ball front, recorded via
/// computer/Android/iPhone compass) turns front sector into a
/// compass sector, LOW, until accel trip (ball moved) or stale.
/// Without it, computer/phone heading is reference only.
String fetchRadarDirectionLabel(FetchDriver driver, DateTime now) {
  final base =
      estimateFetchDirection(driver.events, now, ballId: driver.primaryBallId)
          .label;
  // Single source of truth: same facing the painter rotates by.
  final facing = fetchRadarFacingDeg(driver, now);
  if (facing != null && base.contains('FRONT SECTOR')) {
    final lo = (((facing - 60) % 360).round() % 360).toString().padLeft(3, '0');
    final hi = (((facing + 60) % 360).round() % 360).toString().padLeft(3, '0');
    return 'DIRECTION EST: sector $lo°-$hi° TRUE (sensor facing '
        '${(facing.round() % 360).toString().padLeft(3, '0')}° TRUE '
        'via ${driver.compassFreshAt(now) ? 'ball compass LIVE' : (driver.sensorFacingSource ?? 'manual')}, ±60° cone) '
        '· LOW CONFIDENCE · invalid if ball moves';
  }
  if (fetchRadarFacingInvalidated(driver, now)) {
    return '$base · sensor facing INVALID (ball moved since declared)';
  }
  final ref = driver.operatorRef;
  if (ref != null && ref.isFreshAt(now)) {
    final op = fetchRadarOperator(driver, now);
    if (op != null) return '$base · ${op.label}';
    return '$base · ${ref.label} (reference only — device heading '
        'does not orient the ball)';
  }
  return base;
}

/// OP marker in scope frame: scope up = ball front, so a true
/// GPS bearing may only be drawn rotated by a VALID placement
/// heading. Without one, bearing is label-only (review blocker:
/// mixing north-up bearing into ball-front scope fabricates
/// relative direction).
double? _operatorScopeBearing(FetchDriver driver, DateTime now) {
  final op = fetchRadarOperator(driver, now);
  if (op == null) return null;
  // Facing known: scope is compass-oriented, OP draws at its
  // true GPS bearing. Facing unknown: scope is ball-front-up,
  // a true bearing would fabricate relative direction, so
  // label-only.
  if (fetchRadarFacingDeg(driver, now) == null) return null;
  return op.bearingDeg;
}

/// Valid declared sensor facing (deg true), or null when
/// unknown/invalidated. Manual dial and operator placement
/// heading feed the same driver field. Accel trip more than
/// 5 s after declaration invalidates (5 s grace lets the
/// operator finish turning/placing the sensor and tap the
/// dial without settling trips instantly killing it).
double? fetchRadarFacingDeg(FetchDriver driver, DateTime now) {
  if (driver.compassFreshAt(now)) return driver.compassTrueDeg;
  final deg = driver.sensorFacingDeg;
  final at = driver.sensorFacingAt;
  if (deg == null || at == null) return null;
  if (at.isAfter(now.add(const Duration(seconds: 60)))) return null;
  final moved = driver.events.any((e) =>
      e.accelTrip && e.receivedAt.isAfter(at.add(const Duration(seconds: 5))));
  return moved ? null : deg;
}

bool fetchRadarFacingInvalidated(FetchDriver driver, DateTime now) =>
    !driver.compassFreshAt(now) &&
    (driver.sensorFacingInvalidated ||
        (driver.sensorFacingDeg != null &&
            fetchRadarFacingDeg(driver, now) == null));

/// Scope rotation (radians) for a facing: blip angles are
/// ball-front-relative (front = -pi/2, up). With facing known
/// the scope is compass-oriented (N up), so every ball-relative
/// angle rotates by the facing. Facing 180 flips the sector
/// and fused dot to the bottom — turning the sensor turns
/// the radar (Jeremy, Dec 16). Unknown facing: no rotation,
/// front-up, labelled not-a-bearing as before.
double fetchRadarScopeRotationRad(double? facingDeg) =>
    facingDeg == null ? 0 : facingDeg * math.pi / 180.0;

String fetchRadarFacingLabel(FetchDriver driver, DateTime now) {
  final facing = fetchRadarFacingDeg(driver, now);
  if (facing == null) {
    return fetchRadarFacingInvalidated(driver, now)
        ? 'SENSOR FACING: UNKNOWN (ball moved since declared — '
            're-set facing after turning the sensor)'
        : 'SENSOR FACING: UNKNOWN (no live compass heading — set '
            'facing below or send placement heading)';
  }
  const dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
  final dir = dirs[((facing + 22.5) % 360 ~/ 45)];
  final src = driver.compassFreshAt(now)
      ? 'ball compass LIVE'
      : (driver.sensorFacingSource ?? 'manual');
  return 'SENSOR FACING: ${(facing.round() % 360).toString().padLeft(3, '0')}° TRUE '
      '$dir via $src · '
      'radar compass-oriented, sector turns with sensor';
}

class FetchRadarCard extends StatefulWidget {
  const FetchRadarCard({
    super.key,
    required this.driver,
    required this.now,
    this.cameraCorroboration = const [],
  });

  final FetchDriver driver;
  final DateTime now;

  /// Fresh camera object-class labels (person withheld by
  /// caller), corroboration only — never moves the dot, camera
  /// bearing is not ball-relative.
  final List<String> cameraCorroboration;

  @override
  State<FetchRadarCard> createState() => _FetchRadarCardState();
}

class _FetchRadarCardState extends State<FetchRadarCard> {
  Timer? _tick;
  // Smoothed display position (polar x/y in radius-frac units)
  // per blip key, lerped toward the trail head each tick so the
  // green dot visibly travels instead of teleporting/parking.
  final Map<String, Offset> _display = {};

  /// Scope zoom: outer ring metres (5 / 8 / 15).
  double _scopeMaxM = fetchRadarMaxM;

  @override
  void initState() {
    super.initState();
    // Repaint on a clock, not only on new events: fading and
    // expiry must show even when nothing new arrives (stale dot
    // must disappear on its own).
    _tick = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!mounted) return;
      _advance();
      setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  /// Advance smoothed display position toward the fused trail
  /// head. Runs in the timer tick, never mutating during build.
  void _advance() {
    final now = DateTime.now();
    final blips = fetchRadarBlips(widget.driver.events, now,
        ballId: widget.driver.primaryBallId);
    var seen = false;
    for (final b in blips) {
      if (b.sensor != FetchTripSensor.mmwave ||
          b.displayDistanceM == null ||
          b.estDistanceM != null) {
        continue;
      }
      seen = true;
      final target = Offset(
          math.cos(b.angle) * b.radiusFrac, math.sin(b.angle) * b.radiusFrac);
      final prev = _display['fused'];
      if (prev == null) {
        _display['fused'] = target;
      } else if ((target - prev).distance > 0.02) {
        // Deadband: sub-0.3 m jitter does not move the dot.
        _display['fused'] = Offset(prev.dx + (target.dx - prev.dx) * 0.25,
            prev.dy + (target.dy - prev.dy) * 0.25);
      }
    }
    if (!seen) _display.remove('fused');
  }

  List<FetchRadarBlip> _applyDisplay(List<FetchRadarBlip> blips) {
    final pos = _display['fused'];
    if (pos == null) return blips;
    return [
      for (final b in blips)
        if (b.sensor == FetchTripSensor.mmwave &&
            b.displayDistanceM != null &&
            b.estDistanceM == null)
          FetchRadarBlip(
            sensor: b.sensor,
            at: b.at,
            age: b.age,
            label: b.label,
            estDistanceM: b.estDistanceM,
            estMaxM: b.estMaxM,
            estSource: b.estSource,
            slotIndex: b.slotIndex,
            slotCount: b.slotCount,
            prominent: b.prominent,
            trailFracs: b.trailFracs,
            // Label follows the drawn dot during travel.
            displayDistanceM: pos.distance.clamp(0.06, 1.0) * fetchRadarMaxM,
            angleOverride: math.atan2(pos.dy, pos.dx),
            trailPoints: b.trailPoints,
            confidence: b.confidence,
          )
        else
          b,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final driver = widget.driver;
    // Live clock wins over the parent's build-time stamp so age,
    // fade and expiry advance between events.
    final now =
        DateTime.now().isAfter(widget.now) ? DateTime.now() : widget.now;
    final blips = fetchRadarVisibleBlips(_applyDisplay(
        fetchRadarBlips(driver.events, now, ballId: driver.primaryBallId)));
    final balls = fetchRadarBalls(driver, now);
    final estimate = estimateFetchPeople(driver.events, now,
        ballId: driver.primaryBallId, window: fetchRadarPhysicalMaxAge);
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text('FETCH RADAR — DETECTIONS NEAR THE BALL',
                  style: OutrideType.section(11)),
            ),
            for (final z in [5.0, 8.0, 15.0])
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: ChoiceChip(
                  label: Text('${z.round()}M'),
                  selected: _scopeMaxM == z,
                  onSelected: (_) => setState(() => _scopeMaxM = z),
                  visualDensity: VisualDensity.compact,
                ),
              ),
          ]),
          const SizedBox(height: 6),
          if (fetchRadarGhostSuppressed(driver.events, now,
              ballId: driver.primaryBallId))
            const Text(
              'mmWave static — steady ambient, no mic corroboration: '
              'clutter or still person, dot demoted not removed',
              style: TextStyle(
                fontFamily: OutrideType.mono,
                fontSize: 11,
                color: OutrideColors.muted,
              ),
            ),
          if (widget.cameraCorroboration.isNotEmpty)
            Text(
              'CAMERA corroboration (object class only): '
              '${widget.cameraCorroboration.join(', ')}',
              style: const TextStyle(
                fontFamily: OutrideType.mono,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: OutrideColors.cyan,
              ),
            ),
          // Fused people-count estimate: number, confidence and
          // source always together — never a bare count.
          Text(
            estimate.displayLabel,
            style: const TextStyle(
              fontFamily: OutrideType.mono,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: OutrideColors.onDark,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            fetchRadarDirectionLabel(driver, now),
            style: const TextStyle(
              fontFamily: OutrideType.mono,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: OutrideColors.muted,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            fetchRadarFacingLabel(driver, now),
            style: const TextStyle(
              fontFamily: OutrideType.mono,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: OutrideColors.cyan,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 4),
          // Facing dial: turn the physical mmWave sensor, then
          // tap to match — radar sector/dot turn with it. The
          // ball has no compass, so this declaration IS how
          // Fetch knows which way the sensor faces.
          Wrap(spacing: 4, runSpacing: 4, children: [
            for (final (label, delta) in [
              ('◀ 45°', -45.0),
              ('◀ 15°', -15.0),
              ('▶ 15°', 15.0),
              ('▶ 45°', 45.0),
              ('FLIP 180°', 180.0),
            ])
              OutlinedButton(
                // Relative turns only from a declared facing:
                // FLIP from unknown would fabricate a true heading.
                onPressed: fetchRadarFacingDeg(driver, now) == null
                    ? null
                    : () => setState(() => driver.setSensorFacing(
                        fetchRadarFacingDeg(driver, DateTime.now())! + delta)),
                child: Text(label),
              ),
            for (final (label, deg) in [
              ('N TRUE', 0.0),
              ('E TRUE', 90.0),
              ('S TRUE', 180.0),
              ('W TRUE', 270.0),
            ])
              OutlinedButton(
                onPressed: () => setState(() => driver.setSensorFacing(deg)),
                child: Text(label),
              ),
          ]),
          const SizedBox(height: 8),
          LayoutBuilder(builder: (context, c) {
            final side = math.min(280.0, c.maxWidth);
            return Center(
              child: SizedBox(
                width: side,
                height: side,
                child: CustomPaint(
                  painter: _RadarPainter(
                      blips: blips,
                      balls: balls,
                      scopeMaxM: _scopeMaxM,
                      operatorBearingDeg: _operatorScopeBearing(driver, now),
                      facingDeg: fetchRadarFacingDeg(driver, now)),
                ),
              ),
            );
          }),
          const SizedBox(height: 8),
          if (blips.isEmpty)
            const Text(
              'No fresh detections. Quiet means '
              'nothing fired — not that nothing is there.',
              style: TextStyle(
                fontFamily: OutrideType.mono,
                fontSize: 12,
                color: OutrideColors.muted,
              ),
            )
          else
            for (final b in blips)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '● ${b.label} · ${b.estLabel} · ${b.age.inSeconds}s ago\n  ${b.estSource}',
                  style: TextStyle(
                    fontFamily: OutrideType.mono,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color:
                        (b.prominent ? OutrideColors.green : OutrideColors.cyan)
                            .withValues(alpha: b.strength),
                  ),
                ),
              ),
          for (final ball in balls)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                '● FETCH-${ball.id.toUpperCase()}'
                '${ball.meshed ? ' · MESHED' : ''} · '
                '${ball.distanceM >= 1000 ? '${(ball.distanceM / 1000).toStringAsFixed(2)} KM' : '${ball.distanceM.round()} M'}'
                '${ball.bearingDeg == null ? ' · BEARING UNKNOWN (GPS ERROR)' : ' · ${(ball.bearingDeg!.round() % 360).toString().padLeft(3, '0')}° FROM PRIMARY'}'
                '${ball.distanceM > fetchRadarMaxM ? ' · AT RIM' : ''}',
                style: const TextStyle(
                  fontFamily: OutrideType.mono,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: OutrideColors.green,
                ),
              ),
            ),
          const SizedBox(height: 8),
          const Text(
            'Green dot: fused possible-person point, moving approx '
            'with signal strength/variance + sensor mix inside the '
            'front sector — approx, NOT a measured range or compass '
            'bearing. Cyan dots/icons: supports; their position '
            'around the ring = which sensor fired, NOT a direction. The mmWave dot corroborates '
            'the count, it is not an extra person. Green dots: '
            'other Fetch balls at real GPS bearing/distance. '
            '"Possible people" is as far as it goes — devices are '
            'not people, and never identity.',
            style: TextStyle(
              fontFamily: OutrideType.mono,
              fontSize: 11,
              color: OutrideColors.muted,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}

class _RadarPainter extends CustomPainter {
  const _RadarPainter(
      {required this.blips,
      required this.balls,
      this.scopeMaxM = fetchRadarMaxM,
      this.operatorBearingDeg,
      this.facingDeg});

  /// Declared sensor facing deg true, null = unknown/front-up.
  final double? facingDeg;

  /// Real GPS bearing ball -> operator (computer/phone), when
  /// both ends have fresh fixes. Drawn as a cyan square at rim.
  final double? operatorBearingDeg;

  final List<FetchRadarBlip> blips;
  final List<FetchRadarBall> balls;

  /// Zoom: outer ring metres. Blip radiusFrac is relative to
  /// fetchRadarMaxM; scale and clamp to rim when zoomed in.
  final double scopeMaxM;

  double _scaled(double frac) =>
      (frac * fetchRadarMaxM / scopeMaxM).clamp(0.04, 1.0);

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2 - 14;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = OutrideColors.border;
    for (final m in [15.0, 10.0, 5.0, 2.0]) {
      if (m > scopeMaxM) continue;
      canvas.drawCircle(center, r * m / scopeMaxM, ring);
      _text(
          canvas,
          '${m.round()}M',
          Offset(center.dx + 3, center.dy - r * m / scopeMaxM - 10),
          OutrideColors.muted);
    }
    // Cross hairs.
    canvas.drawLine(Offset(center.dx - r, center.dy),
        Offset(center.dx + r, center.dy), ring);
    canvas.drawLine(Offset(center.dx, center.dy - r),
        Offset(center.dx, center.dy + r), ring);

    // Direction-unknown annulus glow when anything fired: the
    // detection is SOMEWHERE near the ball, all around it.
    if (blips.isNotEmpty) {
      final glow = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = r * 0.3
        ..color =
            OutrideColors.cyan.withValues(alpha: 0.08 * blips.first.strength);
      canvas.drawCircle(center, r * 0.82, glow);
    }

    final rot = fetchRadarScopeRotationRad(facingDeg);
    // Compass labels + FRONT marker when facing is declared:
    // scope is N-up and the sector points where the sensor
    // actually faces. Turning the sensor + updating facing
    // turns wedge, dot and trail together.
    if (facingDeg != null) {
      for (final (label, deg) in [
        ('N TRUE', 0.0),
        ('E TRUE', 90.0),
        ('S TRUE', 180.0),
        ('W', 270.0)
      ]) {
        final a = (deg - 90) * math.pi / 180;
        _text(
            canvas,
            label,
            center +
                Offset(math.cos(a), math.sin(a)) * (r - 10) -
                const Offset(3, 5),
            OutrideColors.cyan);
      }
      final fa = -math.pi / 2 + rot;
      final fdir = Offset(math.cos(fa), math.sin(fa));
      canvas.drawLine(
          center + fdir * (r * 0.86),
          center + fdir * r,
          Paint()
            ..strokeWidth = 3
            ..color = OutrideColors.green);
      _text(canvas, 'FRONT', center + fdir * (r * 0.78) - const Offset(14, 5),
          OutrideColors.green);
    }
    // Front-sector wedge (±60° mmWave cone) when the fused
    // point is present: sector, not a bearing. Rotated by
    // declared facing so it points where the sensor points.
    if (blips.any((b) => b.trailPoints.isNotEmpty)) {
      canvas.drawArc(
        Rect.fromCircle(
            center: center, radius: r * (8 / scopeMaxM).clamp(0.0, 1.0)),
        -math.pi / 2 + rot - 1.05,
        2.10,
        true,
        Paint()..color = OutrideColors.green.withValues(alpha: 0.05),
      );
    }

    // Sensor-channel dots on the ring.
    for (final b in blips) {
      final bRot = b.sensor == FetchTripSensor.mmwave ? rot : 0.0;
      final dir = Offset(math.cos(b.angle + bRot), math.sin(b.angle + bRot));
      // Zone-only estimate: uncertainty bar centre → bound.
      if (b.estDistanceM == null &&
          b.displayDistanceM == null &&
          b.estMaxM != null) {
        canvas.drawLine(
          center + dir * (r * 0.08),
          center + dir * (r * _scaled(b.radiusFrac)),
          Paint()
            ..strokeWidth = 3
            ..color = OutrideColors.cyan.withValues(alpha: 0.35 * b.strength),
        );
      }
      final pos = center + dir * (r * _scaled(b.radiusFrac));
      // Fading trail behind a moving dot. Fused trail points
      // carry their own angle; head (i=0) is the dot itself, so
      // start at i=1 — the green dot follows the latest trail.
      if (b.trailPoints.isNotEmpty) {
        for (var i = 1; i < b.trailPoints.length; i++) {
          final tp = b.trailPoints[i];
          canvas.drawCircle(
            center +
                Offset(math.cos(tp.angle + rot), math.sin(tp.angle + rot)) *
                    (r * _scaled(tp.frac)),
            math.max(1.5, 4.5 - i * 0.4),
            Paint()
              ..color =
                  OutrideColors.green.withValues(alpha: b.strength * 0.45 / i),
          );
        }
      } else {
        for (var i = 0; i < b.trailFracs.length; i++) {
          canvas.drawCircle(
            center + dir * (r * _scaled(b.trailFracs[i])),
            3.5 - i * 0.5,
            Paint()
              ..color = OutrideColors.green
                  .withValues(alpha: b.strength * 0.35 / (i + 1)),
          );
        }
      }
      final isRadioDevice =
          b.sensor == FetchTripSensor.ble || b.sensor == FetchTripSensor.wifi;
      if (!isRadioDevice) {
        canvas.drawCircle(
          pos,
          b.prominent ? 8 : 4.5,
          Paint()
            ..color = (b.prominent ? OutrideColors.green : OutrideColors.cyan)
                .withValues(alpha: 0.25 * b.strength),
        );
      }
      final unknown = b.estDistanceM == null &&
          b.displayDistanceM == null &&
          b.estMaxM == null;
      final clamped = (b.estDistanceM ?? 0) > fetchRadarMaxM;
      if (!isRadioDevice) {
        canvas.drawCircle(
          pos,
          b.prominent ? 4.5 : 2.5,
          Paint()
            ..style = unknown ? PaintingStyle.stroke : PaintingStyle.fill
            ..strokeWidth = 2
            ..color = (b.prominent ? OutrideColors.green : OutrideColors.cyan)
                .withValues(alpha: b.strength),
        );
      }
      // Source icon at the dot (Jeremy, Dec 16): mic = speaker
      // only; mmWave/BLE/Wi-Fi = one signal icon per channel at
      // its location (first dot carries it, extra transmitter
      // dots stay small background); fused person point = green.
      if (b.confidence >= fetchRadarIconConfidenceThreshold &&
          b.strength > 0.15 &&
          !blips.any((o) =>
              o.sensor == b.sensor &&
              o.slotIndex < b.slotIndex &&
              o.confidence >= fetchRadarIconConfidenceThreshold &&
              o.strength > 0.15)) {
        _sensorIcon(canvas, pos + const Offset(10, -14), b.sensor,
            b.prominent ? OutrideColors.green : OutrideColors.cyan, b.strength);
      }
      if (unknown) {
        _text(canvas, '?', pos + const Offset(-2.5, -5), OutrideColors.cyan);
      }
      if (clamped) {
        // Edge-clamp mark: true estimate is past the 8 m rim.
        canvas.drawCircle(
          pos,
          8,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..color = (b.prominent ? OutrideColors.green : OutrideColors.cyan)
                .withValues(alpha: b.strength),
        );
      }
    }

    // Cluster badges: >=3 dots on one radio channel get a count
    // ring at their centroid so clusters read at a glance.
    for (final channel in [FetchTripSensor.ble, FetchTripSensor.wifi]) {
      final group = blips.where((b) => b.sensor == channel).toList();
      if (group.length < 3) continue;
      var centroid = Offset.zero;
      for (final b in group) {
        centroid += Offset(math.cos(b.angle), math.sin(b.angle)) *
            _scaled(b.radiusFrac);
      }
      centroid = center + centroid / group.length.toDouble() * r;
      canvas.drawCircle(
        centroid,
        10,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = OutrideColors.cyan.withValues(alpha: 0.8),
      );
      _text(canvas, 'x${group.length}', centroid + const Offset(-6, -5),
          OutrideColors.cyan);
    }

    // Other balls at true bearing only in compass frame;
    // facing unknown = front-up scope, bearing would fabricate
    // relative direction (same gate as OP marker).
    for (final ball in facingDeg == null ? const <FetchRadarBall>[] : balls) {
      if (ball.bearingDeg == null) continue;
      final a = (ball.bearingDeg! - 90) * math.pi / 180;
      final pos =
          center + Offset(math.cos(a), math.sin(a)) * (r * ball.radiusFrac);
      canvas.drawCircle(pos, 6, Paint()..color = OutrideColors.green);
    }

    if (operatorBearingDeg != null) {
      final a = (operatorBearingDeg! - 90) * math.pi / 180;
      final pos = center + Offset(math.cos(a), math.sin(a)) * (r * 0.92);
      canvas.drawRect(
        Rect.fromCenter(center: pos, width: 9, height: 9),
        Paint()..color = OutrideColors.cyan,
      );
      _text(canvas, 'OP', pos + const Offset(-6, 6), OutrideColors.cyan);
    }

    // Primary ball at centre: purple (matches the map marker).
    canvas.drawCircle(center, 8, Paint()..color = OutrideColors.purple);
    canvas.drawCircle(
      center,
      8,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = OutrideColors.onDark,
    );

    _text(
        canvas,
        facingDeg == null
            ? 'SECTOR RELATIVE TO BALL FRONT — NOT A BEARING'
            : 'TRUE COMPASS SCOPE — SECTOR = SENSOR FACING ±60°',
        Offset(center.dx - 52, center.dy + r - 2),
        OutrideColors.muted);
  }

  void _sensorIcon(Canvas canvas, Offset at, FetchTripSensor s, Color color,
      double strength) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..color = color.withValues(alpha: strength);
    if (s == FetchTripSensor.mic) {
      // Speaker: box + cone + sound arc.
      canvas.drawRect(Rect.fromLTWH(at.dx, at.dy + 3, 3, 5), paint);
      final cone = Path()
        ..moveTo(at.dx + 3, at.dy + 3)
        ..lineTo(at.dx + 8, at.dy)
        ..lineTo(at.dx + 8, at.dy + 11)
        ..lineTo(at.dx + 3, at.dy + 8)
        ..close();
      canvas.drawPath(cone, paint);
      canvas.drawArc(
          Rect.fromCircle(center: at + const Offset(8, 5.5), radius: 4),
          -0.9,
          1.8,
          false,
          paint);
    } else if (s == FetchTripSensor.accel) {
      canvas.drawCircle(at + const Offset(5, 5), 4, paint);
      canvas.drawLine(at + const Offset(5, 1), at + const Offset(5, 9), paint);
    } else {
      // Signal: dot + two radiating arcs (mmWave/BLE/Wi-Fi).
      canvas.drawCircle(at + const Offset(2, 9), 1.6,
          Paint()..color = color.withValues(alpha: strength));
      for (final rad in [5.0, 9.0]) {
        canvas.drawArc(
            Rect.fromCircle(center: at + const Offset(2, 9), radius: rad),
            -1.2,
            1.2,
            false,
            paint);
      }
    }
  }

  void _text(Canvas canvas, String s, Offset at, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
          fontFamily: OutrideType.mono,
          fontSize: 9,
          letterSpacing: 1,
          color: color,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, at);
  }

  @override
  bool shouldRepaint(_RadarPainter old) =>
      old.blips != blips ||
      old.balls != balls ||
      old.scopeMaxM != scopeMaxM ||
      old.operatorBearingDeg != operatorBearingDeg ||
      old.facingDeg != facingDeg;
}
