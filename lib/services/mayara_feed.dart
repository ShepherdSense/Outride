/// Mayara marine-radar ARPA ingest (EXPERIMENTAL, 2026-12-12).
///
/// Mayara (github.com/MarineYachtRadar/mayara-server, Apache-2.0)
/// translates proprietary marine-radar protocols (Navico, Furuno,
/// Raymarine, Garmin, ONWA, Koden) into the Signal K Radar API.
/// Verified against the repo README/DEVELOPER.md and the Signal K
/// Radar API documentation (v3.4.0) on 2026-12-12:
///
///   GET /signalk/v2/api/vessels/self/radars
///     -> {"version":"3.4.0","radars":{"nav1034A":
///          {"brand":"Navico","model":"HALO","name":"HALO 034A",
///           "radarIpAddress":"192.168.1.50"}}}
///   GET /signalk/v2/api/vessels/self/radars/{id}/targets
///     -> [{"id":1,"status":"tracking",
///          "position":{"bearing":0.789,"distance":1852,
///                      "latitude":52.3702,"longitude":4.8952},
///          "motion":{"course":3.14159,"speed":3.34},
///          "danger":{"cpa":150,"tcpa":324},
///          "acquisition":"auto","sourceZone":1,
///          "firstSeen":"2025-01-15T10:25:00Z",
///          "lastSeen":"2025-01-15T10:30:00Z"}]
///   Units: meters, radians [0, 2pi), m/s, seconds. `motion`,
///   `danger`, `position.latitude/longitude`, and `sourceZone`
///   are omitted when unknown. Target states: acquiring ->
///   tracking -> lost. ARPA is optional in the API: a server
///   without it answers 501. Mayara enables its software ARPA
///   tracker with `--targets arpa` (DEVELOPER.md).
///   Default port 6502 (documented examples + client plugins).
///
/// Also documented but NOT used by this v1 transport: the
/// Signal K delta WebSocket `ws://{host}/signalk/v1/stream`
/// (subscribe `radars.*.targets.*`, values carry the same target
/// object; a final `null` value means deleted) and the binary
/// protobuf spoke stream `.../radars/{id}/spokes`. REST polling
/// was chosen because it is provably GET-only (below) and
/// cross-platform, matching the ADOS precedent. Caveat, from
/// the Radar API docs: a provider may treat spoke-stream
/// subscribers as "someone is watching" and let an unwatched
/// radar stand down — whether target polling alone keeps ARPA
/// active on a real Mayara + radar is UNVERIFIED. Run Mayara's
/// own GUI or the brand MFD alongside until proven otherwise.
///
/// Defensive boundary: this feed issues GET requests only, to
/// the two read routes above. It never PUTs a control (power,
/// range, gain, transmit), never POSTs a MARPA acquisition,
/// never DELETEs a target, and never opens the spoke stream.
/// Outride cannot task, tune, or transmit through this lane.
///
/// Mapping honesty:
///  - ARPA is a radar return, not an identity. A track with no
///    matching AIS/cooperative identity is a "dark candidate"
///    (see [classifyMayaraTracks]) — corroboration wording
///    only, never an identification claim. Absence of AIS can
///    mean receiver range, a small boat, a buoy, or clutter.
///  - Only `tracking` targets with a geographic position vote,
///    corroboration/upgrade only (+0.10 class, one cooperative
///    vote per Outride track, freshness-weighted, never
///    originating or vetoing a track; RF tripwire stays
///    authority). `acquiring` is not yet an ARPA-confirmed
///    track; `lost` is stale by definition.
///  - Bearing/distance-only targets (no lat/lon — radar
///    position unavailable upstream) are counted and shown,
///    never voted: projecting them from Outride's own GPS
///    would assume the radar is co-located with the operator.
///  - No `sensor_obs` MOTION emission, same reasoning as the
///    cooperative lane: that field reads as camera motion in
///    the merger and exports as EO evidence that does not
///    exist. Fusion entry is the gated-corroboration lane.
/// Untested against a live Mayara server or marine radar.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import 'cooperative_feed.dart' show haversineM;

/// ARPA target lifecycle states (Radar API v3.4.0).
enum MayaraTargetStatus { acquiring, tracking, lost, unknown }

extension MayaraTargetStatusWire on MayaraTargetStatus {
  static MayaraTargetStatus fromWire(Object? v) =>
      switch ('$v'.trim().toLowerCase()) {
        'acquiring' => MayaraTargetStatus.acquiring,
        'tracking' => MayaraTargetStatus.tracking,
        'lost' => MayaraTargetStatus.lost,
        _ => MayaraTargetStatus.unknown,
      };
}

/// One ARPA target as reported by Mayara. Position is geographic
/// only when Mayara knows the radar's own position; otherwise
/// [lat]/[lon] are null and only bearing/distance are known.
class MayaraArpaTrack {
  const MayaraArpaTrack({
    required this.radarId,
    required this.targetId,
    required this.status,
    required this.receivedAt,
    this.lat,
    this.lon,
    this.bearingDeg,
    this.distanceM,
    this.courseDeg,
    this.speedMps,
    this.cpaM,
    this.tcpaS,
    this.acquisition = '',
    this.firstSeen,
    this.lastSeen,
    this.simulated = false,
  });

  final String radarId;
  final int targetId;
  final MayaraTargetStatus status;
  final DateTime receivedAt;
  final double? lat;
  final double? lon;

  /// True bearing from the radar, degrees [0, 360).
  final double? bearingDeg;
  final double? distanceM;

  /// Course over ground, degrees [0, 360); speed m/s. Null while
  /// ARPA has not computed motion yet.
  final double? courseDeg;
  final double? speedMps;

  /// Closest point of approach (m) / time to CPA (s), when
  /// Mayara computes them. Display/context only; never voted.
  final double? cpaM;
  final double? tcpaS;

  /// `auto` (ARPA) or `manual` (MARPA) as reported; '' unknown.
  final String acquisition;
  final DateTime? firstSeen;
  final DateTime? lastSeen;

  /// Synthetic track from simulated mode. Always labeled.
  final bool simulated;

  bool get positioned => lat != null && lon != null;

  String get key => '$radarId:$targetId';

  String get shownName =>
      '${simulated ? 'SIMULATED ' : ''}ARPA $radarId#$targetId';

  /// Freshness anchor: Mayara's lastSeen when sane, else receive
  /// time. A future lastSeen would pin freshness indefinitely,
  /// so it is clamped to receive time.
  DateTime get freshnessAnchor {
    final ls = lastSeen;
    if (ls == null || ls.isAfter(receivedAt)) return receivedAt;
    return ls;
  }
}

/// Whether an ARPA track has a matching cooperative identity.
enum MayaraIdentityMatch {
  /// A fresh AIS/cooperative position coincides; the identity is
  /// that broadcast's claim, never verified.
  matched,

  /// An AIS/cooperative source is enabled and nothing heard
  /// matches: unidentified/dark candidate. NOT an identification
  /// and NOT proof of a non-cooperative vessel — receiver range,
  /// small craft, buoys, and clutter all look like this.
  darkCandidate,

  /// No AIS/cooperative source enabled, so the check cannot run.
  /// Calling every track "dark" here would be dishonest.
  unchecked,
}

/// One cooperative (AIS) position to cross-check ARPA tracks
/// against. [identityClaim] is the broadcast claim (e.g. MMSI).
class MayaraCooperativePosition {
  const MayaraCooperativePosition({
    required this.lat,
    required this.lon,
    required this.time,
    this.identityClaim,
  });
  final double lat;
  final double lon;
  final DateTime time;
  final String? identityClaim;
}

/// Cross-check ARPA tracks against cooperative positions.
///
/// Pure function. A track matches when a fresh (<= [window])
/// cooperative position lies within [radiusM] — 500 m default
/// because both ARPA centroids and AIS reports are coarse and
/// AIS cadence is slow. Unpositioned tracks are always
/// [MayaraIdentityMatch.unchecked]: there is nothing to match.
Map<String, ({MayaraIdentityMatch match, String? identityClaim})>
    classifyMayaraTracks(
  List<MayaraArpaTrack> tracks,
  List<MayaraCooperativePosition> cooperative, {
  required bool cooperativeSourceEnabled,
  required DateTime now,
  double radiusM = 500,
  Duration window = const Duration(minutes: 5),
}) {
  final nowUtc = now.toUtc();
  final out = <String, ({MayaraIdentityMatch match, String? identityClaim})>{};
  for (final t in tracks) {
    // Only a fresh, ARPA-confirmed (`tracking`) track can be a
    // dark candidate: an acquiring/lost/stale return is not yet
    // (or no longer) a vessel-shaped fact, and counting it
    // inflates the dark number with clutter.
    final age = nowUtc.difference(t.freshnessAnchor);
    final freshTracking = t.status == MayaraTargetStatus.tracking &&
        !age.isNegative &&
        age <= MayaraFeed.window;
    if (!t.positioned || !cooperativeSourceEnabled || !freshTracking) {
      out[t.key] = (match: MayaraIdentityMatch.unchecked, identityClaim: null);
      continue;
    }
    MayaraCooperativePosition? best;
    var bestD = double.infinity;
    for (final c in cooperative) {
      final age = nowUtc.difference(c.time.toUtc());
      if (age.isNegative || age > window) continue;
      final d = haversineM(t.lat!, t.lon!, c.lat, c.lon);
      if (d <= radiusM && d < bestD) {
        best = c;
        bestD = d;
      }
    }
    out[t.key] = best == null
        ? (match: MayaraIdentityMatch.darkCandidate, identityClaim: null)
        : (
            match: MayaraIdentityMatch.matched,
            identityClaim: best.identityClaim
          );
  }
  return out;
}

/// Evidence wording for a Mayara coincidence. Honesty contract:
/// "coincident", never "confirmed", never identity; dark wording
/// says candidate, never dark vessel as fact.
String mayaraEvidenceLine(
  MayaraArpaTrack t,
  double distanceM, {
  MayaraIdentityMatch match = MayaraIdentityMatch.unchecked,
  String? identityClaim,
}) {
  final identity = switch (match) {
    MayaraIdentityMatch.matched =>
      'matching AIS identity claim ${identityClaim ?? '(unnamed)'}',
    MayaraIdentityMatch.darkCandidate =>
      'no matching AIS/cooperative identity heard — '
          'unidentified/dark candidate, not an identification',
    MayaraIdentityMatch.unchecked =>
      'AIS identity unchecked (no cooperative source enabled)',
  };
  return '${t.shownName} radar track coincident with track '
      '(${distanceM.toStringAsFixed(0)}m), $identity '
      '— consistent with, not confirmed';
}

/// GET-only Mayara poller. [get] is injectable for tests; the
/// default performs a real HTTP GET and nothing else.
///
/// In simulated mode no network is touched at all: [pollOnce]
/// synthesizes clearly-labeled ARPA tracks around the origin
/// from [simOriginProvider] (Outride's GPS origin), so the
/// fusion lane can be exercised without a radar.
class MayaraFeed {
  MayaraFeed({
    required String host,
    this.simulated = false,
    this.simOriginProvider,
    Future<({int status, String body})> Function(Uri uri)? get,
  })  : host = sanitizeHost(host),
        _get = get ?? _httpGet;

  /// host or host:port (no scheme/path — [sanitizeHost] strips
  /// them on every construction, so no save path can persist a
  /// pasted URL as the address). Default port 6502 (Mayara's
  /// documented port), including for IPv6 literals.
  final String host;

  /// Normalize an operator-entered address: strip any scheme,
  /// userinfo, path/query/fragment, and bracket a bare IPv6
  /// literal. `http://192.168.1.20:6502/gui` -> `192.168.1.20:6502`;
  /// `::1` -> `[::1]`; `[::1]:7000` stays.
  static String sanitizeHost(String raw) {
    var h = raw.trim();
    h = h.replaceFirst(RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://'), '');
    final cut = h.indexOf(RegExp(r'[/?#]'));
    if (cut >= 0) h = h.substring(0, cut);
    if (h.contains('@')) h = h.split('@').last;
    h = h.trim();
    if (!h.startsWith('[') && ':'.allMatches(h).length > 1) {
      h = '[$h]';
    }
    return h;
  }

  /// Endpoint label for a (possibly unsanitized) host string.
  static String endpointLabelFor(String rawHost) {
    final h = sanitizeHost(rawHost);
    if (h.isEmpty) return 'no address set';
    return 'http://${MayaraFeed(host: h).baseUri.authority}';
  }
  final bool simulated;
  final ({double lat, double lon})? Function()? simOriginProvider;
  final Future<({int status, String body})> Function(Uri uri) _get;

  static const int defaultPort = 6502;
  static const String radarsPath = '/signalk/v2/api/vessels/self/radars';

  /// Corroboration boost class: same +0.10 as every cooperative
  /// lane; the merger pool admits one such vote per track total.
  static const double boost = 0.10;

  /// Freshness window for voting, matching the cooperative lane.
  static const Duration window = Duration(seconds: 60);

  /// Real transport: GET only, redirects NOT followed (a 3xx
  /// could bounce the poller to a GET-actuated route elsewhere),
  /// body capped. No credentials exist to leak; the discipline
  /// is that Outride never sends a radar command.
  static Future<({int status, String body})> _httpGet(Uri uri) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', uri)..followRedirects = false;
      final streamed =
          await client.send(req).timeout(const Duration(seconds: 5));
      if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
        throw StateError('HTTP ${streamed.statusCode} redirect refused');
      }
      const cap = 1024 * 1024;
      final bytes = <int>[];
      await for (final chunk
          in streamed.stream.timeout(const Duration(seconds: 5))) {
        bytes.addAll(chunk);
        if (bytes.length > cap) {
          throw StateError('Mayara response over 1 MiB refused');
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

  Uri get baseUri {
    final h = host;
    // A colon alone does not mean a port: [::1] has colons and
    // no port, and must still get the default.
    final bool hasPort;
    if (h.startsWith('[')) {
      final close = h.indexOf(']');
      hasPort = close >= 0 && h.length > close + 1 && h[close + 1] == ':';
    } else {
      hasPort = RegExp(r':\d+$').hasMatch(h);
    }
    return Uri.parse('http://${hasPort ? h : '$h:$defaultPort'}');
  }

  String get endpointLabel => simulated
      ? 'SIMULATED (no radar)'
      : host.isEmpty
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

  /// Radar API version string from the radars envelope, if seen.
  String? apiVersion;

  /// Radar ids from the last successful listing, with display
  /// names (`brand model`) when reported.
  final Map<String, String> radars = {};

  final Map<String, MayaraArpaTrack> _tracks = {};

  List<MayaraArpaTrack> get tracks => List.unmodifiable(_tracks.values);
  bool get running => _polling;

  int get positionedCount => _tracks.values.where((t) => t.positioned).length;
  int get unpositionedCount => _tracks.length - positionedCount;

  String get statusLine {
    if (simulated) {
      return 'Mayara SIMULATED ARPA (${_tracks.length} synthetic '
          'track(s), corroboration only — no radar)';
    }
    if (host.trim().isEmpty) return 'no Mayara address set';
    final err = lastError;
    if (err != null) return 'Mayara poll failed: $err';
    if (lastOkAt == null) return 'Mayara not polled yet';
    final extra = [
      if (unpositionedCount > 0)
        '$unpositionedCount bearing-only (no position)',
      if (malformed > 0) '$malformed malformed',
    ].join(' · ');
    return 'Mayara ARPA (${radars.length} radar(s), '
        '${_tracks.length} target(s), corroboration only)'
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
    _tracks.clear();
    radars.clear();
  }

  static double? _num(Object? v) =>
      v is num && v.isFinite ? v.toDouble() : null;

  static double? _bounded(double? v, double lo, double hi) =>
      (v != null && v >= lo && v <= hi) ? v : null;

  /// Radians [0, 2pi) per spec; tolerate a hair outside, reject
  /// anything that cannot be an angle in that convention (a
  /// degrees value like 270 lands here and is dropped, not
  /// silently misread).
  static double? _radToDeg(Object? v) {
    final r = _num(v);
    if (r == null || r < -0.01 || r > 2 * math.pi + 0.01) return null;
    var deg = r * 180 / math.pi;
    deg %= 360;
    if (deg < 0) deg += 360;
    return deg;
  }

  static DateTime? _time(Object? v) {
    if (v is! String) return null;
    return DateTime.tryParse(v)?.toUtc();
  }

  static String _cap(Object? v, int n) {
    if (v is! String) return '';
    final clean = v.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
    return clean.length > n ? clean.substring(0, n) : clean;
  }

  /// Parse the `GET .../radars` envelope. Returns radar id ->
  /// display name. Tolerates a bare id-keyed map (pre-envelope
  /// shape) but never invents radars from other shapes.
  Map<String, String> parseRadars(Object? decoded) {
    final out = <String, String>{};
    if (decoded is! Map) {
      malformed++;
      return out;
    }
    final version = decoded['version'];
    if (version is String) apiVersion = _cap(version, 32);
    final map = decoded['radars'] is Map ? decoded['radars'] as Map : decoded;
    for (final e in map.entries) {
      if (out.length >= 8) break;
      final id = _cap('${e.key}', 64);
      if (id.isEmpty || id == 'version' || id == 'radars') continue;
      // Dot segments / separators in an id would let the
      // targets URL resolve off the read route (`.`/`..` are
      // not percent-encoded). A radar id is a name, never a
      // path — reject, count, move on.
      if (id == '.' ||
          id == '..' ||
          id.contains('/') ||
          id.contains('\\')) {
        malformed++;
        continue;
      }
      var name = id;
      if (e.value is Map) {
        final m = e.value as Map;
        final label = [
          _cap(m['brand'], 32),
          _cap(m['model'], 32),
          _cap(m['name'], 48),
        ].where((s) => s.isNotEmpty).join(' ');
        if (label.isNotEmpty) name = label;
      }
      out[id] = name;
    }
    return out;
  }

  /// Parse one `GET .../radars/{id}/targets` array. Malformed
  /// entries are counted and skipped; never throws.
  List<MayaraArpaTrack> parseTargets(
      String radarId, Object? decoded, DateTime receivedAt) {
    final out = <MayaraArpaTrack>[];
    if (decoded is! List) {
      malformed++;
      return out;
    }
    for (final raw in decoded.take(256)) {
      if (raw is! Map) {
        malformed++;
        continue;
      }
      final idRaw = raw['id'];
      if (idRaw is! num || !idRaw.isFinite) {
        malformed++;
        continue;
      }
      double? lat, lon, bearingDeg, distanceM;
      final pos = raw['position'];
      if (pos is Map) {
        bearingDeg = _radToDeg(pos['bearing']);
        distanceM = _bounded(_num(pos['distance']), 0, 200000);
        final la = _num(pos['latitude']);
        final lo = _num(pos['longitude']);
        // (0,0) is "no position", never a place a vessel is.
        if (la != null &&
            lo != null &&
            !(la == 0 && lo == 0) &&
            la.abs() <= 90 &&
            lo.abs() <= 180) {
          lat = la;
          lon = lo;
        }
      }
      double? courseDeg, speedMps;
      final motion = raw['motion'];
      if (motion is Map) {
        courseDeg = _radToDeg(motion['course']);
        // 60 m/s ~ 117 kn: above any vessel ARPA should report;
        // beyond that is a parse/unit error, dropped not voted.
        speedMps = _bounded(_num(motion['speed']), 0, 60);
      }
      double? cpaM, tcpaS;
      final danger = raw['danger'];
      if (danger is Map) {
        cpaM = _bounded(_num(danger['cpa']), 0, 200000);
        tcpaS = _bounded(_num(danger['tcpa']), 0, 86400);
      }
      out.add(MayaraArpaTrack(
        radarId: radarId,
        targetId: idRaw.toInt(),
        status: MayaraTargetStatusWire.fromWire(raw['status']),
        receivedAt: receivedAt,
        lat: lat,
        lon: lon,
        bearingDeg: bearingDeg,
        distanceM: distanceM,
        courseDeg: courseDeg,
        speedMps: speedMps,
        cpaM: cpaM,
        tcpaS: tcpaS,
        acquisition: _cap(raw['acquisition'], 16),
        firstSeen: _time(raw['firstSeen']),
        lastSeen: _time(raw['lastSeen']),
      ));
    }
    return out;
  }

  /// One poll cycle. Never throws; errors land in [lastError].
  /// Snapshot semantics per radar: a successful targets listing
  /// replaces that radar's tracks wholesale (a target Mayara no
  /// longer lists is gone, not lingering). A failed listing
  /// keeps the old tracks until freshness expires them.
  Future<void> pollOnce({DateTime? now}) async {
    if (_inFlight) return;
    if (!simulated && host.trim().isEmpty) return;
    _inFlight = true;
    polls++;
    final nowUtc = (now ?? DateTime.now()).toUtc();
    try {
      if (simulated) {
        _synthesize(nowUtc);
      } else {
        await _pollLive(nowUtc);
      }
      lastError = null;
      lastOkAt = nowUtc;
    } catch (e) {
      lastError = '$e';
    } finally {
      // Prune stale tracks even when the poll failed: a dead
      // server must not leave yesterday's targets on screen
      // (or in the dark-candidate count) indefinitely.
      _tracks.removeWhere(
          (_, t) => nowUtc.difference(t.freshnessAnchor) > window);
      _inFlight = false;
      onUpdate?.call();
    }
  }

  Future<void> _pollLive(DateTime nowUtc) async {
    final listing = await _get(baseUri.resolve(radarsPath));
    if (listing.status != 200) {
      throw StateError('HTTP ${listing.status} on $radarsPath');
    }
    final decodedListing = jsonDecode(listing.body);
    // A 200 with the wrong shape is a failure, not "zero
    // radars": surface it so the operator sees a broken
    // endpoint instead of a quiet empty sea. (Bare id-keyed
    // map = pre-envelope shape, still tolerated.)
    final listingShapeOk = decodedListing is Map &&
        (decodedListing['radars'] is Map ||
            (!decodedListing.containsKey('radars') &&
                decodedListing.values.every((v) => v is Map)));
    if (!listingShapeOk) {
      malformed++;
      throw StateError(
          'wrong shape on $radarsPath (expected a radars object)');
    }
    final found = parseRadars(decodedListing);
    radars
      ..clear()
      ..addAll(found);
    // Radars that vanished from the listing take their tracks
    // with them.
    _tracks.removeWhere((_, t) => !found.containsKey(t.radarId));
    String? firstError;
    for (final id in found.keys) {
      final path = '$radarsPath/${Uri.encodeComponent(id)}/targets';
      try {
        final r = await _get(baseUri.resolve(path));
        if (r.status == 501) {
          throw StateError('HTTP 501 — ARPA not implemented/enabled on this '
              'Mayara server (start it with --targets arpa)');
        }
        if (r.status != 200) {
          throw StateError('HTTP ${r.status} on $path');
        }
        final decodedTargets = jsonDecode(r.body);
        if (decodedTargets is! List) {
          malformed++;
          throw StateError(
              'wrong shape on $path (expected a target list)');
        }
        final parsed = parseTargets(id, decodedTargets, nowUtc);
        _tracks.removeWhere((_, t) => t.radarId == id);
        for (final t in parsed) {
          _tracks[t.key] = t;
        }
      } catch (e) {
        // One radar failing must not blank the others.
        firstError ??= '$e';
      }
    }
    if (firstError != null && found.isNotEmpty) {
      throw StateError(firstError);
    }
  }

  /// Synthetic ARPA tracks for simulated mode: three vessels on
  /// slow deterministic circuits around the origin, one still
  /// acquiring, one bearing-only. Every track is flagged
  /// [MayaraArpaTrack.simulated] and named SIMULATED.
  void _synthesize(DateTime nowUtc) {
    final origin = simOriginProvider?.call();
    _tracks.clear();
    radars
      ..clear()
      ..['SIMULATED'] = 'SIMULATED radar (no hardware)';
    if (origin == null) return;
    final t = nowUtc.millisecondsSinceEpoch / 1000.0;
    MayaraArpaTrack vessel(
      int id, {
      required double radiusM,
      required double periodS,
      required double phase,
      MayaraTargetStatus status = MayaraTargetStatus.tracking,
      bool positioned = true,
    }) {
      final ang = phase + 2 * math.pi * (t % periodS) / periodS;
      final east = radiusM * math.sin(ang);
      final north = radiusM * math.cos(ang);
      final lat = origin.lat + north / 111320.0;
      final lon = origin.lon +
          east /
              (111320.0 *
                  math.cos(origin.lat * math.pi / 180).abs().clamp(0.01, 1));
      final course = (ang * 180 / math.pi + 90) % 360;
      return MayaraArpaTrack(
        radarId: 'SIMULATED',
        targetId: id,
        status: status,
        receivedAt: nowUtc,
        lat: positioned ? lat : null,
        lon: positioned ? lon : null,
        bearingDeg: (ang * 180 / math.pi) % 360,
        distanceM: radiusM,
        courseDeg: course,
        speedMps: 2 * math.pi * radiusM / periodS,
        acquisition: 'auto',
        firstSeen: nowUtc.subtract(const Duration(minutes: 5)),
        lastSeen: nowUtc,
        simulated: true,
      );
    }

    for (final track in [
      vessel(1, radiusM: 800, periodS: 900, phase: 0.4),
      vessel(2, radiusM: 1500, periodS: 1400, phase: 2.6),
      vessel(3,
          radiusM: 500,
          periodS: 700,
          phase: 4.2,
          status: MayaraTargetStatus.acquiring),
      vessel(4, radiusM: 2200, periodS: 1800, phase: 5.5, positioned: false),
    ]) {
      _tracks[track.key] = track;
    }
  }

  /// Best positioned, ARPA-confirmed (`tracking`) coincidence,
  /// +0.10 class, freshness-weighted. One vote from this lane;
  /// the app-level pool admits one cooperative vote per track
  /// total across all lanes.
  ({MayaraArpaTrack track, double distanceM, double freshness01})?
      bestCoincidence({
    required double lat,
    required double lon,
    required DateTime now,
    required double radiusM,
  }) {
    final nowUtc = now.toUtc();
    ({MayaraArpaTrack track, double distanceM, double freshness01})? best;
    for (final t in _tracks.values) {
      if (t.status != MayaraTargetStatus.tracking) continue;
      if (!t.positioned) continue;
      final age = nowUtc.difference(t.freshnessAnchor);
      if (age.isNegative || age > window) continue;
      final freshness = 1.0 - age.inMicroseconds / window.inMicroseconds;
      if (freshness <= 0) continue;
      final d = haversineM(lat, lon, t.lat!, t.lon!);
      if (d > radiusM) continue;
      if (best == null || freshness > best.freshness01) {
        best = (track: t, distanceM: d, freshness01: freshness);
      }
    }
    return best;
  }
}
