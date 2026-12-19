/// Fetch driver: "The Fetch" throwable sensor ball.
///
/// Listens on the shared UDP 49160 hub ([NodeUdpHub]) — the same
/// universal ingestion path as every other Outride sensor — for the
/// ball's fused-event JSON:
///
///   {"event":"FUSED","mag_g":1.02,"mic_rms":31772.0,
///    "accel_trip":false,"mic_trip":false,"mmwave_trip":true,
///    "ble_trip":false,"wifi_trip":false,
///    "ble_nearby":15,"wifi_beacons":0,
///    "fix":false,"sats":0,"lat":null,"lon":null,"lora":"NOT_YET"}
///
/// and its 10 s GPS heartbeat {"gps":"status","fix":...,"sats":...}.
/// Since Dec 2026 the LR20 bridge ALSO speaks Sensor Protocol BINARY
/// on the same hub — {"type":"sensor_obs","obs":"BINARY",
/// "sensor":"lr20:fetch-ball","triggered":<bool>,
/// "zone":"fetch-ball","zone_label":"fetch-ball <sources>",
/// "t":<unix s>, plus the five trip bools, mag_g, mic_rms,
/// ble_nearby, wifi_beacons, sats, lora} — with lat/lon present ONLY
/// on a GPS fix. Those datagrams land in the same event store, marked
/// UNTRUSTED (raw unauthenticated LoRa, no encryption). BFI extras
/// riding on them are never read — BFI is dead per the Dec 7, 2026
/// bench verdict. Corroboration does NOT flow through this driver:
/// the same datagrams reach GenericSensorDriver (SENSOR BUS), which
/// is the path that feeds app_state's corroboration (capped +0.10,
/// upgrade-only). Fetch itself stays display-only here.
/// Today the bench bridge forwards the ball's serial lines to UDP
/// 49160; later the LoRa link carries the same JSON. The wire format
/// is the firmware's — this driver parses it, never redefines it.
///
/// CORROBORATION ONLY, by construction: [poll] returns no
/// [LinkSample]s, so the ball can never drive the RF tripwire, the
/// tracker, or the confidence merger in v1. Its events are displayed
/// on the Fetch view and are available to a future merger arm (the
/// model already carries the GPS position a geometry gate would
/// need). Whether Fetch trips should feed the tripwire is a
/// follow-up decision for the operator — it is not wired in here.
///
/// HONEST SCOPE: presence/movement data from a ball that hears,
/// feels, and sees motion and reports its own position. Never
/// identity, never a camera feed, never fire-control. BLE/Wi-Fi
/// tripwires watch device addresses, never who owns them; the ball
/// is listen-only and this driver transmits nothing.
///
/// SPEC NOTE (fusion_architecture_spec.md §10 item 2, new-sensor
/// onboarding checklist) — recorded as a deliberate deviation, not
/// silent drift: (a) the wire format is the ball's bespoke FUSED
/// JSON, not the typed Sensor Protocol RANGE/BINARY/MOTION
/// observations — but it rides the same transport (UDP 49160 via
/// NodeUdpHub, including its flood guard, 16 KB cap, and optional
/// source allowlist); (b) merger weight is explicitly zero —
/// display-only, a staged decision (whether Fetch trips feed the
/// tripwire is a follow-up for the operator; §3.1 fusion-on-connect
/// as written is not yet met); (c) timestamps are receive time,
/// satisfying §5 (the ball sends no clock); (d) the per-node
/// baseline lives on the ball (first two radio scans after boot,
/// ~10 s); (e) admission control is the hub allowlist, off by
/// default — same as the other sensor drivers.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/fetch_event.dart';
import '../models/link_sample.dart';
import 'node_udp_hub.dart';
import 'operator_reference.dart';
import 'wmm_declination.dart';
import 'dart:math' as math;
import 'radio_driver.dart';

class FetchDriver extends RadioDriver {
  FetchDriver();

  /// Bounded event store: newest first. Oldest evicted first.
  final List<FetchEvent> _events = [];

  /// Latest GPS heartbeat (null until the first one arrives).
  FetchGpsStatus? _latestGps;

  /// Per-ball latest GPS + first-seen order (primary = 'fetch'
  /// when present, else the first ball heard).
  final Map<String, FetchGpsStatus> _gpsByBall = {};
  final List<String> _ballOrder = [];
  final Map<String, FetchEvent> _latestByBall = {};

  List<String> get ballIds {
    _pruneBalls(DateTime.now());
    return List.unmodifiable(_ballOrder);
  }

  Map<String, FetchGpsStatus> get gpsByBall => Map.unmodifiable(_gpsByBall);
  FetchEvent? latestForBall(String id) => _latestByBall[id];
  String? get primaryBallId => _ballOrder.contains('fetch')
      ? 'fetch'
      : (_ballOrder.isEmpty ? null : _ballOrder.first);

  int _malformed = 0;
  int _ingested = 0;

  /// LR20 bridge datagrams ingested (Sensor Protocol BINARY from
  /// 'lr20:fetch-ball'). Every one is UNTRUSTED — raw unauthenticated
  /// LoRa, no encryption — and is marked so on the event itself.
  int _lr20Ingested = 0;

  int get lr20IngestedCount => _lr20Ingested;

  /// True once any LR20 (UNTRUSTED) event has arrived. The Fetch
  /// view surfaces this; the Sensors row shows it too.
  bool get hasUntrustedEvents => _events.any((e) => e.untrusted);

  /// Max fused events kept. At the high-rate 250 ms heartbeat the
  /// ball sends ~2 events/s, so the old cap of 100 held under a
  /// minute and trip events were pushed out before the radar's
  /// 2-minute window expired — dots blipped and vanished while
  /// Jeremy stood in front of the mmWave (Dec 16). 2400 covers
  /// the full 10-minute maxAge at heartbeat rate.
  static const int maxStored = 2400;

  /// Events older than this are pruned (they're history; the
  /// recorder owns history for RF links, and the ball's serial log
  /// owns it here).
  static const Duration maxAge = Duration(minutes: 10);

  @override
  String get driverId => 'fetch';

  @override
  String get label => 'FETCH';

  @override
  bool get isImplemented => true;

  @override
  String get emptyHint =>
      'Listening on UDP 49160 — no Fetch events yet. Start the LR20 '
      'bridge (python lr20_bridge.py --port COM3) to forward the '
      'ball\'s LoRa reports, or the bench bridge '
      '(tools/fetch_serial_bridge) for the serial JSON path.';

  /// A display-only driver: an empty poll is normal (the ball only
  /// sends on a trip), never a fault. Without this override the
  /// poller would set a permanent "error" on the FETCH status every
  /// poll, and deployment health would read degraded/blind even
  /// while Fetch events are flowing.
  @override
  bool get emptyPollIsError => false;

  /// Deliberately NOT overridden: sampleMaxAge only governs
  /// LinkSample staleness, and this driver emits none.

  int get ingestedCount => _ingested;

  /// When a report last ARRIVED here (wall clock at ingest), not
  /// the event's own timestamp: a bridge clock skewed ahead must
  /// not make a reporting ball look future-dated/dead, and a
  /// delayed replay must not resurrect one.
  DateTime? _lastArrivalAt;
  DateTime? get lastHeardAt => _lastArrivalAt;

  /// A Fetch counts as CONNECTED only when a ball has actually
  /// reported recently — a configured driver alone is not a ball.
  /// Heartbeat is 10 s; 90 s tolerates LoRa/bridge gaps without
  /// keeping a dead ball's tab alive. This gates the Fetch bottom
  /// tab: it appears when a ball connects, leaves when it goes quiet.
  static const Duration connectedWindow = Duration(seconds: 90);

  bool isConnectedAt(DateTime now) {
    final at = lastHeardAt;
    if (at == null) return false;
    final age = now.difference(at);
    return !age.isNegative && age <= connectedWindow;
  }

  @override
  int get eventsHeard => _ingested;
  int get malformedCount => _malformed;

  /// Fused events, newest first (read-only view).
  List<FetchEvent> get events => List.unmodifiable(_events);

  /// Latest GPS heartbeat, or null when none has arrived.
  FetchGpsStatus? get latestGps => _latestGps;

  /// Latest operator reference (computer/Android/iPhone GPS +
  /// heading). Freshness checked by callers via isFreshAt.
  OperatorReference? _operatorRef;
  OperatorReference? get operatorRef => _operatorRef;

  @visibleForTesting
  void operatorRefForTest(OperatorReference r) {
    _operatorRef = r;
    if (r.ballFrontHeadingDeg != null && r.ballFrontHeadingAt != null) {
      setSensorFacing(r.ballFrontHeadingDeg!,
          source: r.source, at: r.ballFrontHeadingAt);
    }
  }

  /// Declared mmWave sensor facing, degrees true (0=N, 90=E).
  /// The ball has NO magnetometer, so it cannot know this by
  /// itself: the operator declares it (in-app dial, or a
  /// computer/Android/iPhone placement heading via
  /// operator_ref). Turning the physical sensor 180 degrees
  /// changes nothing the ball can report — the radar only
  /// turns when this facing is updated to match (Jeremy,
  /// Dec 16: turned sensor 180, dots unchanged). Invalidated
  /// by an accel trip after a short settling grace, because a
  /// moved ball's facing is unknown again until re-declared.
  double? _sensorFacingDeg;
  DateTime? _sensorFacingAt;
  String? _sensorFacingSource;
  double? get sensorFacingDeg => _sensorFacingDeg;
  DateTime? get sensorFacingAt => _sensorFacingAt;
  String? get sensorFacingSource => _sensorFacingSource;
  bool _sensorFacingInvalidated = false;
  bool get sensorFacingInvalidated => _sensorFacingInvalidated;
  // Live ball compass (LIS3MDL when fitted), per ball, trusted
  // path only (unauthenticated LoRa heading never orients).
  final Map<String, ({double deg, DateTime at, double? q})> _compass = {};
  final Map<String, double> _compassPending = {};
  double? get compassTrueDeg => _compass[primaryBallId]?.deg;
  DateTime? get compassAt => _compass[primaryBallId]?.at;
  double? get compassQuality => _compass[primaryBallId]?.q;
  bool compassFreshAt(DateTime now) {
    final c = _compass[primaryBallId];
    return c != null &&
        now.difference(c.at) <= const Duration(seconds: 15) &&
        !c.at.isAfter(now.add(const Duration(seconds: 60)));
  }

  void _ingestCompass(FetchEvent e) {
    if (e.untrusted) return;
    if (e.receivedAt.isAfter(DateTime.now().add(const Duration(seconds: 60))))
      return;
    final prev = _compass[e.ballId];
    if (prev != null && !e.receivedAt.isAfter(prev.at)) return;
    // Require quality + sane field: uncalibrated heading is not LIVE.
    if ((e.headingTrueDeg != null || e.headingMagDeg != null) &&
        (e.compassQuality == null ||
            e.compassQuality! < 0.2 ||
            e.magFieldUt == null ||
            e.magFieldUt! < 15 ||
            e.magFieldUt! > 75)) {
      _compass.remove(e.ballId);
      return;
    }
    double? t = e.headingTrueDeg;
    final wmm = (e.gpsFix && e.lat != null && e.lon != null)
        ? wmmDeclinationDeg(e.lat!, e.lon!, e.receivedAt)
        : null;
    if (e.declinationDeg != null &&
        wmm != null &&
        (e.declinationDeg! - wmm).abs() > 2) return;
    if (e.headingMagDeg != null) {
      final d = e.declinationDeg ?? wmm;
      if (d != null) {
        final mt = (e.headingMagDeg! + d) % 360;
        if (t != null && ((t - mt + 540) % 360 - 180).abs() > 5) return;
        t ??= mt;
      }
    }
    if (t == null) return;
    if (prev != null) {
      final dt = e.receivedAt.difference(prev.at).inMilliseconds / 1000.0;
      var delta = ((t - prev.deg + 540) % 360) - 180;
      if (delta.abs() > 45) {
        final pend = _compassPending[e.ballId];
        if (pend == null || ((t - pend + 540) % 360 - 180).abs() > 15) {
          _compassPending[e.ballId] = t;
          return; // confirm large jump
        }
      }
      _compassPending.remove(e.ballId);
      final alpha = dt >= 2 ? 1.0 : 1 - math.exp(-dt / 0.4);
      t = (prev.deg + delta * alpha) % 360;
    }
    _compass[e.ballId] = (deg: t, at: e.receivedAt, q: e.compassQuality);
    // Compass proved manual facing wrong: never resurrect it on stale.
    if (_sensorFacingDeg != null &&
        ((t - _sensorFacingDeg! + 540) % 360 - 180).abs() > 15) {
      clearSensorFacing();
    }
    _sensorFacingInvalidated = false;
  }

  void setSensorFacing(double deg,
      {String source = 'manual dial', DateTime? at}) {
    final when = at ?? DateTime.now();
    // Precedence: a refreshing bridge re-emitting an old
    // placement heading must not clobber a newer manual dial.
    if (_sensorFacingAt != null && when.isBefore(_sensorFacingAt!)) return;
    _sensorFacingDeg = deg % 360.0;
    _sensorFacingAt = when;
    _sensorFacingSource = source;
    _sensorFacingInvalidated = false;
  }

  void clearSensorFacing() {
    _sensorFacingDeg = null;
    _sensorFacingAt = null;
    _sensorFacingSource = null;
  }

  /// Newest event, or null when the store is empty.
  FetchEvent? get latest => _events.isEmpty ? null : _events.first;

  /// When [sensor] last tripped, or null when it never has in the
  /// stored window. Used by the view's per-sensor "last trip" state.
  DateTime? lastTripAt(FetchTripSensor sensor) {
    for (final e in _events) {
      if (e.tripped(sensor)) return e.receivedAt;
    }
    return null;
  }

  /// True when the newest event tripped [sensor].
  bool latestTripped(FetchTripSensor sensor) {
    final l = latest;
    return l != null && l.tripped(sensor);
  }

  /// Test hook: feed one event directly.
  @visibleForTesting
  void ingestForTest(FetchEvent e) => _ingest(e);

  /// Test hook: feed one GPS heartbeat directly.
  @visibleForTesting
  void gpsForTest(FetchGpsStatus s) => _ingestGps(s);

  /// Test hook: feed one raw UDP datagram body.
  @visibleForTesting
  void datagramForTest(String text) => _onDatagram(text);

  @override
  Future<List<LinkSample>> poll() async {
    await NodeUdpHub.ensureListening(_onDatagram);
    _prune();
    // Deliberately no LinkSamples: the ball is corroboration/display
    // only in v1 (see the class doc). An empty poll is NOT an error
    // for this driver — see [emptyPollIsError]; the poller must not
    // treat "the ball is quiet" as "the radio is broken".
    return const [];
  }

  void _onDatagram(String text) {
    Map<String, dynamic>? j;
    try {
      j = jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      return; // not JSON / not ours; other drivers' traffic passes by
    }
    // Only messages that look like ours are counted malformed when
    // they fail to parse — anything else belongs to another driver.
    final event = j['event'];
    final gps = j['gps'];
    if (event != null) {
      if ('$event'.toUpperCase() != 'FUSED') return;
      final e = FetchEvent.tryParseJson(j);
      if (e == null) {
        _malformed++;
        return;
      }
      _ingest(e);
      return;
    }
    if (gps != null) {
      if ('$gps'.toLowerCase() != 'status') return;
      final s = FetchGpsStatus.tryParseJson(j);
      if (s == null) {
        _malformed++;
        return;
      }
      _ingestGps(s);
      return;
    }
    // LR20 bridge: Sensor Protocol BINARY datagrams from
    // 'lr20:fetch-ball'. Same UDP 49160 hub, same event store — the
    // ball's LoRa reports are the same fused events, carried as
    // typed observations instead of bespoke FUSED JSON. BFI extras
    // are never read here (see FetchEvent.tryParseBinaryJson — BFI
    // is dead). Any OTHER sensor's BINARY datagram belongs to the
    // SENSOR BUS (GenericSensorDriver), never to Fetch: it passes by
    // silently, exactly like other drivers' traffic.
    if ('${j['type']}' == 'sensor_obs' &&
        '${j['obs']}'.toUpperCase() == 'BINARY' &&
        ('${j['sensor']}' == 'lr20:fetch-ball' ||
            '${j['sensor']}'.startsWith('lr20:fetch-ball:'))) {
      final e = FetchEvent.tryParseBinaryJson(j);
      if (e == null) {
        _malformed++;
        return;
      }
      _lr20Ingested++;
      _ingest(e);
      return;
    }
    if ('${j['type']}' == 'operator_ref') {
      final r = OperatorReference.tryParseJson(j);
      if (r == null) {
        _malformed++;
        return;
      }
      _operatorRef = r;
      if (r.ballFrontHeadingDeg != null && r.ballFrontHeadingAt != null) {
        // Reject stale/future placement stamps: an ancient or
        // future-dated heading must not orient the radar or
        // defeat accel invalidation.
        final age = DateTime.now().difference(r.ballFrontHeadingAt!);
        if (age <= const Duration(minutes: 10) &&
            age >= const Duration(seconds: -60)) {
          setSensorFacing(r.ballFrontHeadingDeg!,
              source: r.source, at: r.ballFrontHeadingAt);
        }
      }
      _ingested++;
      return;
    }
    // No event/gps key: not a Fetch message; ignore silently.
  }

  void _ingest(FetchEvent e) {
    _ingestCompass(e);
    // Latch facing invalidation (declared facing only; live
    // compass supersedes it and is never accel-invalidated): clear it here so it cannot
    // revive when the accel event later prunes from the store.
    if (e.accelTrip &&
        !compassFreshAt(e.receivedAt) &&
        _sensorFacingAt != null &&
        e.receivedAt
            .isAfter(_sensorFacingAt!.add(const Duration(seconds: 5)))) {
      clearSensorFacing();
      _sensorFacingInvalidated = true;
    }
    _lastArrivalAt = DateTime.now();
    _ingested++;
    _events.insert(0, e);
    if (_events.length > maxStored) {
      // Trip retention priority (review): evict oldest non-trip
      // heartbeats first so a chatty source cannot push the
      // primary ball's trip history out of the radar window.
      var excess = _events.length - maxStored;
      for (var i = _events.length - 1; i >= 0 && excess > 0; i--) {
        if (!_events[i].anyTrip) {
          _events.removeAt(i);
          excess--;
        }
      }
      if (_events.length > maxStored) {
        _events.removeRange(maxStored, _events.length);
      }
    }
    // Every fused event refreshes the GPS picture — the heartbeat
    // is 10 s, events are faster. ONE RULE in both paths (heartbeat
    // and event): a fix carries the position; a no-fix report
    // CLEARS it. "No fix" means the position is unknown, not "last
    // known" — a stale position must never outlive the fix that
    // produced it.
    // A delayed older datagram must not overwrite a fresher fix
    // (or clear it with a stale no-fix).
    final status = FetchGpsStatus(
      receivedAt: e.receivedAt,
      gpsFix: e.gpsFix,
      sats: e.sats,
      lat: e.lat,
      lon: e.lon,
      ballId: e.ballId,
      meshed: e.meshed,
      meshLinks: e.meshLinks,
      untrusted: e.untrusted,
    );
    // Per-ball registry always updates; only the shared latest
    // picture is guarded against a delayed older datagram.
    _rememberBall(status);
    if (_latestGps == null || !e.receivedAt.isBefore(_latestGps!.receivedAt)) {
      _latestGps = status;
    }
    _latestByBall[e.ballId] = e;
    _pruneAt(DateTime.now());
  }

  void _ingestGps(FetchGpsStatus s) {
    _lastArrivalAt = DateTime.now();
    _ingested++;
    _latestGps = s;
    _rememberBall(s);
  }

  static const int maxBalls = 16;

  void _rememberBall(FetchGpsStatus s) {
    _pruneBalls(DateTime.now());
    if (!_ballOrder.contains(s.ballId)) {
      if (_ballOrder.length >= maxBalls) return; // flood guard
      _ballOrder.add(s.ballId);
    }
    _gpsByBall[s.ballId] = s;
  }

  void _pruneBalls(DateTime now) {
    _ballOrder.removeWhere((id) {
      final g = _gpsByBall[id];
      final dead = g == null || now.difference(g.receivedAt) > maxAge;
      if (dead) {
        _gpsByBall.remove(id);
        _latestByBall.remove(id);
      }
      return dead;
    });
  }

  void _prune() => _pruneAt(DateTime.now());

  void _pruneAt(DateTime now) {
    final cutoff = now.subtract(maxAge);
    _events.removeWhere((e) => e.receivedAt.isBefore(cutoff));
  }

  @override
  Future<bool> probe() async {
    await NodeUdpHub.ensureListening(_onDatagram);
    return NodeUdpHub.isBound;
  }

  @override
  void dispose() => NodeUdpHub.release(_onDatagram);
}

// Wired into radio_driver.dart as driver id 'fetch'
// (driverTypes: 'FETCH (throwable sensor ball)').
// No config address needed — the driver listens, the ball talks.
