/// Fetch honest people-count estimate — PURE logic, unit-testable.
///
/// Jeremy (Dec 16, 2026): when Fetch detects three distinct, voice
/// should say "three possible people" and the radar should show all
/// the dots, not one. This file is where "distinct" is decided, and
/// the honesty rules are the whole point:
///
/// 1. A single LD2420 OT1 mmWave pin CANNOT count people. mmWave
///    alone is "possible person" (at least one), never a number > 1,
///    no matter how often it re-trips. Same for the mic (loudness is
///    not a headcount) and accel (the ball moved).
/// 2. Numbers > 1 come ONLY from distinct radio transmitters
///    tripping the BLE/Wi-Fi tripwires, by the strongest evidence
///    the wire supports, per channel:
///    a. transmitter list with (hashed) ids — distinct ids deduped
///       across the window;
///    b. a distinct-new count field (ble_new / wifi_new);
///    c. today's wire: the ble_nearby / wifi_beacons total rising
///       above its pre-trip baseline (net new advertisers/beacons).
///       Noisy — address rotation and scan variance move these
///       counts — so it is labelled LOW confidence and only counts
///       when that channel's tripwire actually fired.
///    A bare trip bool with none of the above is ONE channel dot
///    and no multi-person claim, ever. Counting repeat trip events
///    as distinct people would be fabrication; it is not done.
/// 3. Devices are not people. One person can carry phone + watch +
///    earbuds (3 BLE transmitters); three people can carry one
///    phone between them. So the wording is capped at "possible
///    people", the point estimate is the conservative lower bound,
///    and confidence for a people count never exceeds MEDIUM.
/// 4. BLE + Wi-Fi double-count guard: the same phone trips both.
///    Point estimate = max(bleDistinct, wifiDistinct); the sum is
///    shown only as the top of the device range.
/// 5. mmWave/mic corroboration upgrades wording from "new devices"
///    to "possible people" (something is physically moving/sounding
///    near the ball, not just radios appearing) and raises
///    confidence one notch. Corroboration never adds a person to
///    the count — the mmWave dot is evidence, not +1.
/// 6. Never identity. Transmitter ids arrive hashed (see
///    fetch_event.dart) and are never displayed; dots are labelled
///    "BLE DEVICE 2", not by address.
library;

import '../models/fetch_event.dart';

enum FetchEstimateConfidence { low, medium }

extension FetchEstimateConfidenceLabel on FetchEstimateConfidence {
  String get label => switch (this) {
        FetchEstimateConfidence.low => 'LOW',
        FetchEstimateConfidence.medium => 'MEDIUM',
      };
}

/// How one channel's distinct count was derived.
enum FetchDistinctMethod { ids, countField, countDelta, tripOnly, none }

/// Per-channel distinct-transmitter breakdown (radar + estimate
/// share this so the dots and the number can never disagree).
class FetchChannelDistinct {
  const FetchChannelDistinct({
    required this.channel,
    required this.distinct,
    required this.method,
    required this.transmitters,
    required this.latestTripAt,
    this.transmitterAt = const {},
    this.baselineCount,
    this.peakCount,
  });

  final FetchTripSensor channel;

  /// Distinct tripping transmitters supported by the data.
  /// 0 = channel did not trip in the window. 1 with
  /// [FetchDistinctMethod.tripOnly] = tripped, distinctness unknown.
  final int distinct;
  final FetchDistinctMethod method;

  /// Deduped tripping transmitters (ids method; may be shorter
  /// than [distinct] when a count field reported more).
  final List<FetchTransmitter> transmitters;

  /// Newest trip of this channel in the window, if any.
  final DateTime? latestTripAt;

  /// Last-seen time per hashed transmitter key, so a radar dot
  /// ages by its own transmitter, not the channel's latest trip.
  final Map<String, DateTime> transmitterAt;

  /// countDelta evidence: pre-trip baseline total and peak total.
  final int? baselineCount;
  final int? peakCount;

  String get sourceLabel {
    final name = channel == FetchTripSensor.ble ? 'BLE' : 'Wi-Fi';
    return switch (method) {
      FetchDistinctMethod.ids =>
        '$distinct distinct $name transmitter${distinct == 1 ? '' : 's'} tripped (ids)',
      FetchDistinctMethod.countField =>
        '$distinct distinct new $name transmitter${distinct == 1 ? '' : 's'} reported',
      FetchDistinctMethod.countDelta =>
        '$name count rose $baselineCount→$peakCount (+$distinct net new)',
      FetchDistinctMethod.tripOnly =>
        '$name tripwire fired (no distinct count on wire)',
      FetchDistinctMethod.none => '$name quiet',
    };
  }
}

/// The fused estimate for one ball over one window.
class FetchPeopleEstimate {
  const FetchPeopleEstimate({
    required this.possiblePeople,
    required this.deviceRangeLow,
    required this.deviceRangeHigh,
    required this.confidence,
    required this.source,
    required this.mmwaveCorroborated,
    required this.micCorroborated,
    required this.ble,
    required this.wifi,
    required this.atLeast,
  });

  /// Conservative point estimate, or null when the data cannot
  /// support a count at all (mic/accel only, or quiet). Never
  /// derived from mmWave/mic/accel alone beyond 1.
  final int? possiblePeople;

  /// Distinct-device range: low = max channel, high = BLE+Wi-Fi
  /// sum (same device can trip both, so high is a ceiling).
  final int deviceRangeLow;
  final int deviceRangeHigh;

  final FetchEstimateConfidence confidence;

  /// Plain-language provenance, always shown with the number.
  final String source;

  final bool mmwaveCorroborated;
  final bool micCorroborated;
  final FetchChannelDistinct ble;
  final FetchChannelDistinct wifi;

  /// True when [possiblePeople] is a floor, not a count (mmWave
  /// OT1: at least one, cannot count more).
  final bool atLeast;

  bool get corroborated => mmwaveCorroborated || micCorroborated;

  /// Spoken base phrase for a multi-detection, or null to fall back
  /// to the per-sensor phrase. Capped wording: "possible people"
  /// only with physical corroboration; radios alone stay devices.
  String? get spokenBase {
    final n = possiblePeople;
    if (n == null || n < 2) return null;
    final word = numberWord(n);
    final floor = atLeast ? 'At least ${word.toLowerCase()}' : word;
    if (corroborated) {
      // Jeremy's phrasing: sound-led scene says so first
      // ("Sound, three possible people").
      if (micCorroborated && !mmwaveCorroborated) {
        return 'Sound, ${floor[0].toLowerCase()}${floor.substring(1)} '
            'possible people';
      }
      return '$floor possible people';
    }
    return '$floor new devices';
  }

  /// One-line display label: estimate + confidence + source.
  String get displayLabel {
    final n = possiblePeople;
    if (n == null) {
      return 'PEOPLE COUNT UNKNOWN · ${confidence.label} CONFIDENCE · $source';
    }
    final range = deviceRangeHigh > deviceRangeLow
        ? ' (devices $deviceRangeLow–$deviceRangeHigh)'
        : '';
    final floor = atLeast ? 'AT LEAST ' : '';
    return 'ESTIMATE: $floor$n POSSIBLE ${n == 1 ? 'PERSON' : 'PEOPLE'}'
        '$range · ${confidence.label} CONFIDENCE · $source';
  }

  static String numberWord(int n) {
    const words = [
      'Zero',
      'One',
      'Two',
      'Three',
      'Four',
      'Five',
      'Six',
      'Seven',
      'Eight',
      'Nine',
      'Ten',
    ];
    return n >= 0 && n < words.length ? words[n] : '$n';
  }
}

/// Default fusion window: detections this close together are one
/// scene. Radar passes its own (2 min) window.
const Duration fetchEstimateWindow = Duration(seconds: 90);

/// How far back a count-delta baseline may come from.
const Duration fetchBaselineWindow = Duration(minutes: 10);

/// Hard cap on any people estimate. A ball hearing 40 advertisers
/// in a crowd must not claim 40 people; past this the honest word
/// is the cap itself, labelled.
const int fetchPeopleEstimateCap = 10;

/// Estimate possible people near one ball from its event history.
/// [events] may include stale events (filtered by window) and,
/// when [ballId] is given, other balls (filtered out). With no
/// [ballId] every ball's events fuse — callers plotting one ball
/// must pass it. [now] is explicit so tests drive it exactly.
FetchPeopleEstimate estimateFetchPeople(
  List<FetchEvent> events,
  DateTime now, {
  String? ballId,
  Duration window = fetchEstimateWindow,
}) {
  final mine = [
    for (final e in events)
      if (ballId == null || e.ballId == ballId) e,
  ];
  bool inWindow(FetchEvent e) {
    final age = now.difference(e.receivedAt);
    // Bridge clock skew a little ahead is fresh, not future garbage;
    // far-future stamps are dropped, never shown as a detection.
    return age <= window && age >= const Duration(seconds: -60);
  }

  final recent = mine.where(inWindow).toList();
  final mmwave = recent.any((e) => e.mmwaveTrip);
  final mic = recent.any((e) => e.micTrip);
  final ble = _channelDistinct(FetchTripSensor.ble, mine, recent, now, window);
  final wifi =
      _channelDistinct(FetchTripSensor.wifi, mine, recent, now, window);

  // Trip-only channels contribute a floor of 1 device, not a
  // distinct count: they must not inflate a multi-person claim.
  int counted(FetchChannelDistinct c) =>
      c.method == FetchDistinctMethod.tripOnly ? 0 : c.distinct;
  final bleCounted = counted(ble);
  final wifiCounted = counted(wifi);
  final low = bleCounted > wifiCounted ? bleCounted : wifiCounted;
  final high = bleCounted + wifiCounted;

  final corroboration = [
    if (mmwave) 'mmWave movement',
    if (mic) 'mic sound',
  ].join(' + ');
  final radioSource = [
    if (ble.distinct > 0) ble.sourceLabel,
    if (wifi.distinct > 0) wifi.sourceLabel,
  ].join('; ');

  if (low >= 2) {
    final capped = low > fetchPeopleEstimateCap;
    final n = capped ? fetchPeopleEstimateCap : low;
    // Confidence: ids/count-field + physical corroboration is the
    // best this sensor set can do for PEOPLE (devices ≠ people),
    // so MEDIUM is the ceiling. Count-delta or uncorroborated
    // radios stay LOW.
    final strongMethod = [ble, wifi].any((c) =>
        c.distinct == low &&
        (c.method == FetchDistinctMethod.ids ||
            c.method == FetchDistinctMethod.countField));
    final confidence = (strongMethod && (mmwave || mic))
        ? FetchEstimateConfidence.medium
        : FetchEstimateConfidence.low;
    return FetchPeopleEstimate(
      possiblePeople: n,
      deviceRangeLow: low,
      deviceRangeHigh: high,
      confidence: confidence,
      source: [
        radioSource,
        if (corroboration.isNotEmpty) 'corroborated by $corroboration',
        if (capped) 'capped at $fetchPeopleEstimateCap',
        'devices are not people — possible only, never identity',
      ].join(' · '),
      mmwaveCorroborated: mmwave,
      micCorroborated: mic,
      ble: ble,
      wifi: wifi,
      atLeast: capped,
    );
  }

  if (mmwave) {
    // OT1 presence: at least one possible person, count beyond
    // that is unknowable from this pin. A single distinct radio
    // alongside does not raise it to a counted 1 either — it is
    // corroboration of presence, still a floor.
    return FetchPeopleEstimate(
      possiblePeople: 1,
      deviceRangeLow: low,
      deviceRangeHigh: high,
      confidence: FetchEstimateConfidence.medium,
      source: [
        'mmWave presence (OT1 cannot count people)',
        if (radioSource.isNotEmpty) radioSource,
        if (mic) 'corroborated by mic sound',
      ].join(' · '),
      mmwaveCorroborated: true,
      micCorroborated: mic,
      ble: ble,
      wifi: wifi,
      atLeast: true,
    );
  }

  if (low == 1) {
    return FetchPeopleEstimate(
      possiblePeople: 1,
      deviceRangeLow: 1,
      deviceRangeHigh: high,
      confidence: FetchEstimateConfidence.low,
      source: [
        radioSource,
        if (mic) 'corroborated by mic sound',
        'one device is not proof of a person',
      ].join(' · '),
      mmwaveCorroborated: false,
      micCorroborated: mic,
      ble: ble,
      wifi: wifi,
      atLeast: false,
    );
  }

  // No counted distinct devices and no mmWave: mic/accel/radio
  // trip-only/quiet cannot support a people count. Say so.
  final anyTrip = recent.any((e) => e.anyTrip);
  return FetchPeopleEstimate(
    possiblePeople: null,
    deviceRangeLow: 0,
    deviceRangeHigh: 0,
    confidence: FetchEstimateConfidence.low,
    source: !anyTrip
        ? 'no detections in window — quiet is not proof nobody is there'
        : [
            if (radioSource.isNotEmpty) radioSource,
            if (mic) 'mic sound (loudness cannot count people)',
            if (recent.any((e) => e.accelTrip)) 'ball moved',
          ].join(' · '),
    mmwaveCorroborated: false,
    micCorroborated: mic,
    ble: ble,
    wifi: wifi,
    atLeast: false,
  );
}

FetchChannelDistinct _channelDistinct(
  FetchTripSensor channel,
  List<FetchEvent> mine,
  List<FetchEvent> recent,
  DateTime now,
  Duration window,
) {
  final tripped = recent.where((e) => e.tripped(channel)).toList()
    ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
  final latestTripAt = tripped.isEmpty ? null : tripped.first.receivedAt;

  // (a) Distinct hashed ids across the window. Anonymous entries
  // (no id) count only within their own event — take the largest
  // single-event anonymous count, never a cross-event sum.
  // Evidence only counts on events where this channel actually
  // tripped: a baseline scan listing nearby transmitters (trip
  // bool false) is context, not a detection.
  final evidence = recent.where((e) => e.tripped(channel)).toList();
  var anonMax = 0;
  for (final e in evidence) {
    final anon = e
        .transmittersFor(channel)
        .where((t) => t.tripped && t.key == null)
        .length;
    if (anon > anonMax) anonMax = anon;
  }
  // Walk newest-first so each key carries its freshest RSSI.
  final freshByKey = <String, FetchTransmitter>{};
  final transmitterAt = <String, DateTime>{};
  final recentSorted = [...evidence]
    ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
  for (final e in recentSorted) {
    for (final t in e.transmittersFor(channel)) {
      if (t.tripped && t.key != null) {
        freshByKey.putIfAbsent(t.key!, () => t);
        transmitterAt.putIfAbsent(t.key!, () => e.receivedAt);
      }
    }
  }
  final transmitters = freshByKey.values.toList();
  final idDistinct = transmitters.length + anonMax;

  // (b) Distinct-new count field: largest single-scan report in
  // the window (scans overlap; summing would double-count).
  var countField = 0;
  for (final e in evidence) {
    final n = e.newCountFor(channel) ?? 0;
    if (n > countField) countField = n;
  }

  // (c) Count delta vs pre-trip baseline (today's wire). Only when
  // the channel tripped: ambient churn without a trip is not a
  // detection. Baseline = lowest total seen before the window's
  // first trip of this channel, within the baseline horizon;
  // peak = highest total at/after that trip. Net rise only.
  int? baseline;
  int? peak;
  var delta = 0;
  if (tripped.isNotEmpty) {
    int? totalOf(FetchEvent e) =>
        channel == FetchTripSensor.ble ? e.bleNearby : e.wifiBeacons;
    final firstTrip = tripped.last.receivedAt;
    for (final e in mine) {
      final total = totalOf(e);
      if (total == null) continue;
      final age = now.difference(e.receivedAt);
      if (e.receivedAt.isBefore(firstTrip) &&
          age <= fetchBaselineWindow &&
          age >= const Duration(seconds: -60)) {
        if (baseline == null || total < baseline) baseline = total;
      }
      // Peak only from events where this channel tripped: a later
      // ambient count rise on someone else's trip is churn, not
      // distinct detections by this tripwire.
      if (e.tripped(channel) &&
          !e.receivedAt.isBefore(firstTrip) &&
          age <= window &&
          age >= const Duration(seconds: -60)) {
        if (peak == null || total > peak) peak = total;
      }
    }
    if (baseline != null && peak != null && peak > baseline) {
      delta = peak - baseline;
    } else {
      baseline = null;
      peak = null;
    }
  }

  // Strongest evidence wins; ties prefer ids > count > delta.
  var distinct = 0;
  var method = FetchDistinctMethod.none;
  if (idDistinct > 0) {
    distinct = idDistinct;
    method = FetchDistinctMethod.ids;
  }
  if (countField > distinct) {
    distinct = countField;
    method = FetchDistinctMethod.countField;
  }
  if (delta > distinct) {
    distinct = delta;
    method = FetchDistinctMethod.countDelta;
  }
  if (distinct == 0 && tripped.isNotEmpty) {
    distinct = 1;
    method = FetchDistinctMethod.tripOnly;
  }
  return FetchChannelDistinct(
    channel: channel,
    distinct: distinct,
    method: method,
    transmitters: transmitters,
    latestTripAt: latestTripAt,
    transmitterAt: transmitterAt,
    baselineCount: method == FetchDistinctMethod.countDelta ? baseline : null,
    peakCount: method == FetchDistinctMethod.countDelta ? peak : null,
  );
}

/// Best-effort direction sector for one ball, fused from every
/// sensor — with the single-ball limits stated in the label.
///
/// What one ball can and cannot know:
/// - The LD2420 mmWave looks out ONE face of the ball (its front,
///   ~±60° cone, ≤8 m). A fresh mmWave trip is the only sensor
///   with any directionality at all: movement is in the front
///   sector, relative to wherever the ball's front ended up.
/// - Mic, BLE, Wi-Fi, BFI are omnidirectional here: they confirm
///   presence/activity, never a bearing.
/// - The accel knows gravity (tilt), not heading — no
///   magnetometer — so "front sector" cannot be turned into a
///   compass bearing after a throw. Anyone claiming one from
///   this sensor set is fabricating it.
/// Confidence: MEDIUM only when mmWave is fresh AND corroborated
/// by another physical/radio trip in the same window; LOW for
/// mmWave alone; UNKNOWN (no sector) without mmWave.
({String label, FetchEstimateConfidence? confidence})
    estimateFetchDirection(
  List<FetchEvent> events,
  DateTime now, {
  String? ballId,
  Duration window = const Duration(seconds: 30),
}) {
  bool fresh(FetchEvent e) {
    final age = now.difference(e.receivedAt);
    return age <= window && age >= const Duration(seconds: -60);
  }

  final recent = [
    for (final e in events)
      if ((ballId == null || e.ballId == ballId) && fresh(e)) e,
  ];
  final mmwave = recent.any((e) => e.mmwaveTrip);
  if (!mmwave) {
    final anyTrip = recent.any((e) => e.anyTrip);
    return (
      label: anyTrip
          ? 'DIRECTION UNKNOWN · omni sensors only (mic/radio/BFI '
              'cannot point) · single ball, no heading reference'
          : 'DIRECTION UNKNOWN · nothing fresh',
      confidence: null,
    );
  }
  final corroborators = [
    if (recent.any((e) => e.micTrip)) 'mic',
    if (recent.any((e) => e.bleTrip)) 'BLE',
    if (recent.any((e) => e.wifiTrip)) 'Wi-Fi',
  ];
  // Omni corroboration strengthens PRESENCE, never the sector:
  // direction confidence stays LOW (review fix).
  final conf = FetchEstimateConfidence.low;
  return (
    label: 'DIRECTION EST: FRONT SECTOR of ball (±60° mmWave cone, '
        '≤8 m) · ${conf.label} CONFIDENCE · mmWave'
        '${corroborators.isEmpty ? ' alone' : ' + ${corroborators.join(' + ')}'}'
        ' · relative to ball front, NOT a compass bearing '
        '(no magnetometer; throw orientation unknown)'
        '${corroborators.isEmpty ? '' : ' · presence corroborated, sector still LOW'}',
    confidence: conf,
  );
}
