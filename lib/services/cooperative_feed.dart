/// Cooperative-track UDP feed (EXPERIMENTAL, 2026-12-11).
///
/// External receive-only bridges (AIRSPACE dongle serial bridge,
/// remoteid-sentinel sidecar bridge) emit one JSON datagram per
/// cooperative broadcast track on the shared UDP 49160 hub:
///
///     {"type":"cooperative_track","feed":"airspace",
///      "identity":"1581F5FHJ229R00N3K7P","lat":35.1,"lon":-79.0,
///      "alt_m":80.0,"speed_mps":9.0,"heading_deg":270.0,
///      "rssi_dbm":-71,"protocol":"astm_ble","t":1796100000}
///
/// Why a dedicated datagram instead of sensor_obs MOTION: MOTION
/// puts the aircraft position in the sensor-position field, which
/// the merger reads as camera motion (+0.15, wrong note) and ZMeta
/// exports as EO from a camera that does not exist. Cooperative
/// broadcasts get their own lane: corroboration/upgrade only,
/// +0.10 class, freshness-weighted, never originating a track,
/// never vetoing, never exported as camera evidence.
///
/// Identity is a broadcast CLAIM (spoofable), never verified.
/// An RF-silent drone emits no Remote ID — absence means nothing.
/// A trust verdict of suspicious/spoofed (remoteid-sentinel
/// grading, advisory) earns no corroboration: that is an integrity
/// check on asserted data, not a sensor veto — it never subtracts
/// from or downgrades an Outride track.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'node_udp_hub.dart';

/// Which external bridge a cooperative datagram came from.
enum CoopFeed {
  airspace,
  remoteIdSentinel,
}

extension CoopFeedLabel on CoopFeed {
  String get wire => switch (this) {
        CoopFeed.airspace => 'airspace',
        CoopFeed.remoteIdSentinel => 'remoteid-sentinel',
      };
  String get label => switch (this) {
        CoopFeed.airspace => 'AIRSPACE',
        CoopFeed.remoteIdSentinel => 'Remote ID sentinel',
      };

  static CoopFeed? fromWire(Object? v) => switch ('$v'.trim().toLowerCase()) {
        'airspace' => CoopFeed.airspace,
        'remoteid-sentinel' || 'remoteid_sentinel' => CoopFeed.remoteIdSentinel,
        _ => null,
      };
}

/// Advisory trust grading carried on the datagram (remoteid /
/// remoteid-sentinel verdicts). Ungraded is the honest default for
/// feeds that cannot grade (AIRSPACE CSV has no raw payloads).
enum RidTrust { ungraded, plausible, authenticated, suspicious, spoofed }

extension RidTrustWire on RidTrust {
  static RidTrust fromWire(Object? v) =>
      switch ('$v'.trim().toLowerCase()) {
        'plausible' => RidTrust.plausible,
        'authenticated' => RidTrust.authenticated,
        'suspicious' => RidTrust.suspicious,
        'spoofed' => RidTrust.spoofed,
        _ => RidTrust.ungraded,
      };

  /// Suspicious/spoofed asserted data earns no corroboration.
  bool get earnsCorroboration =>
      this != RidTrust.suspicious && this != RidTrust.spoofed;
}

/// Placeholder labels that are NOT an identity claim.
const Set<String> kNoIdentityLabels = {'', 'RID SOURCE', 'UNKNOWN'};

/// Normalize a broadcast identity claim, or null when the label
/// carries no identity (pre-Basic-ID placeholder). One drone heard
/// by several receivers carries the same claim — this is the
/// cross-feed dedupe key, so it must be stable.
String? normalizeIdentity(Object? raw) {
  if (raw is! String) return null;
  final v = raw.trim().toUpperCase();
  if (kNoIdentityLabels.contains(v)) return null;
  if (v.length > 64) return null;
  return v;
}

/// One cooperative broadcast track observation.
class CooperativeObservation {
  const CooperativeObservation({
    required this.feed,
    required this.lat,
    required this.lon,
    required this.time,
    this.identityClaim,
    this.displayName = '',
    this.altM,
    this.speedMps,
    this.headingDeg,
    this.rssiDbm,
    this.protocol,
    this.trust = RidTrust.ungraded,
    this.operatorLat,
    this.operatorLon,
  });

  final CoopFeed feed;
  final double lat;
  final double lon;
  final DateTime time;
  final String? identityClaim;
  final String displayName;
  final double? altM;
  final double? speedMps;
  final double? headingDeg;
  final int? rssiDbm;
  final String? protocol;
  final RidTrust trust;

  /// Operator position when broadcast. Stored for the operator's
  /// own awareness only: never votes, never exported.
  final double? operatorLat;
  final double? operatorLon;

  /// Cross-feed dedupe key: identity when claimed, else feed+name
  /// (unidentified tracks never merge across feeds).
  String get dedupeKey => identityClaim != null
      ? 'rid:$identityClaim'
      : '${feed.wire}:${displayName.toUpperCase()}';

  String get shownName =>
      displayName.isNotEmpty ? displayName : (identityClaim ?? 'unidentified');
}

/// Advisory in-app consistency grading (remoteid-sentinel subset
/// that does not need raw payloads): flags an identity whose
/// reported positions jump implausibly, or many identities sharing
/// one operator position. Advisory only — a flag withholds this
/// layer's corroboration, it never touches the RF track.
class RidConsistencyGrader {
  final Map<String, CooperativeObservation> _lastByIdentity = {};
  final Map<String, DateTime> _flaggedAt = {};
  final Map<String, Map<String, DateTime>> _identitiesByOperator = {};

  /// Flags expire: one GPS glitch must not withhold corroboration
  /// for the whole session.
  static const Duration flagTtl = Duration(minutes: 10);
  static const int maxTracked = 512;

  Set<String> get flaggedIdentities => Set.unmodifiable(_flaggedAt.keys);

  bool isFlagged(String? identity, [DateTime? now]) {
    if (identity == null) return false;
    final at = _flaggedAt[identity];
    if (at == null) return false;
    final n = (now ?? DateTime.now()).toUtc();
    if (n.difference(at) > flagTtl) {
      _flaggedAt.remove(identity);
      return false;
    }
    return true;
  }

  void observe(CooperativeObservation o) {
    final id = o.identityClaim;
    if (id == null) return;
    final prev = _lastByIdentity[id];
    if (prev != null && o.time.isAfter(prev.time)) {
      final dt = o.time.difference(prev.time).inMilliseconds / 1000.0;
      if (dt >= 1 && dt <= 30) {
        final d = haversineM(prev.lat, prev.lon, o.lat, o.lon);
        // >250 m/s implied ground speed is not a small UAS.
        // Distance floor keeps GPS jitter from tripping it.
        if (d > 500 && d / dt > 250) _flaggedAt[id] = o.time;
      }
    }
    if (prev == null || o.time.isAfter(prev.time)) {
      _lastByIdentity[id] = o;
    }
    final opLat = o.operatorLat, opLon = o.operatorLon;
    if (opLat != null && opLon != null) {
      final key =
          '${opLat.toStringAsFixed(5)},${opLon.toStringAsFixed(5)}';
      final set = _identitiesByOperator.putIfAbsent(key, () => {});
      set[id] = o.time;
      set.removeWhere(
          (_, t) => o.time.difference(t) > const Duration(minutes: 10));
      // One operator position claiming many distinct aircraft at
      // once is a flood signature (sentinel cross-track check).
      if (set.length >= 5) {
        for (final i in set.keys) {
          _flaggedAt[i] = o.time;
        }
      }
      if (_identitiesByOperator.length > maxTracked) {
        _identitiesByOperator.remove(_identitiesByOperator.keys.first);
      }
    }
    if (_lastByIdentity.length > maxTracked) {
      _lastByIdentity.remove(_lastByIdentity.keys.first);
    }
    if (_flaggedAt.length > maxTracked) {
      _flaggedAt.remove(_flaggedAt.keys.first);
    }
  }

  void clear() {
    _lastByIdentity.clear();
    _flaggedAt.clear();
    _identitiesByOperator.clear();
  }
}

double haversineM(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371000.0;
  final p1 = lat1 * math.pi / 180, p2 = lat2 * math.pi / 180;
  final dp = (lat2 - lat1) * math.pi / 180;
  final dl = (lon2 - lon1) * math.pi / 180;
  final a = math.sin(dp / 2) * math.sin(dp / 2) +
      math.cos(p1) * math.cos(p2) * math.sin(dl / 2) * math.sin(dl / 2);
  return 2 * r * math.asin(math.min(1, math.sqrt(a)));
}

/// Bounded store + coincidence check for cooperative datagrams.
class CooperativeFeedStore {
  CooperativeFeedStore({this.windowSeconds = 60});

  final int windowSeconds;
  static const int maxObservations = 256;
  static const double boost = 0.10;

  final Map<String, CooperativeObservation> _byKey = {};
  final RidConsistencyGrader grader = RidConsistencyGrader();

  /// Identities a sentinel verdict graded suspicious/spoofed,
  /// sticky across feeds/lanes until expiry: the same claim
  /// arriving ungraded via another receiver earns nothing either.
  final Map<String, DateTime> _trustBlockedAt = {};

  Set<String> blockedIdentities(DateTime now) {
    final nowUtc = now.toUtc();
    _trustBlockedAt.removeWhere((_, t) =>
        nowUtc.difference(t) > RidConsistencyGrader.flagTtl);
    return {
      ..._trustBlockedAt.keys,
      for (final id in grader.flaggedIdentities)
        if (grader.isFlagged(id, nowUtc)) id,
    };
  }
  int parseErrors = 0;
  int accepted = 0;

  /// Parse one hub datagram. Returns the observation when it is a
  /// valid cooperative_track for an enabled feed, else null.
  /// Never throws.
  CooperativeObservation? ingest(String text,
      {required Set<CoopFeed> enabledFeeds, DateTime? now}) {
    try {
      final t = text.trim();
      if (!t.startsWith('{')) return null;
      final d = jsonDecode(t);
      if (d is! Map<String, dynamic>) return null;
      if (d['type'] != 'cooperative_track') return null;
      final feed = CoopFeedLabel.fromWire(d['feed']);
      if (feed == null || !enabledFeeds.contains(feed)) return null;
      double? num_(Object? v) =>
          v is num && v.isFinite ? v.toDouble() : null;
      final lat = num_(d['lat']), lon = num_(d['lon']);
      if (lat == null || lon == null) {
        parseErrors++;
        return null;
      }
      // (0,0) is "no location yet" in every Remote ID dialect —
      // never a position.
      if (lat == 0 && lon == 0) return null;
      if (lat.abs() > 90 || lon.abs() > 180) {
        parseErrors++;
        return null;
      }
      final nowUtc = (now ?? DateTime.now()).toUtc();
      var time = nowUtc;
      final ts = num_(d['t']);
      if (ts != null && ts > 0) {
        time = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round(),
            isUtc: true);
        // Future timestamps would pin freshness indefinitely.
        if (time.isAfter(nowUtc.add(const Duration(seconds: 30)))) {
          time = nowUtc;
        }
      }
      String cap(Object? v, int n) {
        if (v is! String) return '';
        final clean = v.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
        return clean.length > n ? clean.substring(0, n) : clean;
      }

      final opLat = num_(d['operator_lat']);
      final opLon = num_(d['operator_lon']);
      final obs = CooperativeObservation(
        feed: feed,
        lat: lat,
        lon: lon,
        time: time,
        identityClaim: normalizeIdentity(d['identity']),
        displayName: cap(d['display_name'] ?? d['identity'], 64),
        altM: _bounded(num_(d['alt_m']), -1000, 20000),
        speedMps: _bounded(num_(d['speed_mps']), 0, 300),
        headingDeg: _bounded(num_(d['heading_deg']), 0, 360),
        rssiDbm: _bounded(num_(d['rssi_dbm']), -140, 0)?.round(),
        protocol: cap(d['protocol'], 32).isEmpty
            ? null
            : cap(d['protocol'], 32),
        trust: RidTrustWire.fromWire(d['trust']),
        operatorLat: (opLat != null && opLat.abs() <= 90 && opLat != 0)
            ? opLat
            : null,
        operatorLon: (opLon != null && opLon.abs() <= 180 && opLon != 0)
            ? opLon
            : null,
      );
      if (!obs.trust.earnsCorroboration && obs.identityClaim != null) {
        _trustBlockedAt[obs.identityClaim!] = obs.time;
        if (_trustBlockedAt.length > RidConsistencyGrader.maxTracked) {
          _trustBlockedAt.remove(_trustBlockedAt.keys.first);
        }
      }
      // Untrusted-trust datagrams never grade (a spoofed jump must
      // not flag the real drone).
      if (obs.trust.earnsCorroboration) grader.observe(obs);
      final existing = _byKey[obs.dedupeKey];
      if (existing != null && !obs.time.isAfter(existing.time)) {
        return null; // newest wins; stale retransmit never regresses
      }
      if (existing == null && _byKey.length >= maxObservations) {
        // Evict oldest rather than pinning the store.
        String? oldestKey;
        DateTime? oldestTime;
        for (final e in _byKey.entries) {
          if (oldestTime == null || e.value.time.isBefore(oldestTime)) {
            oldestTime = e.value.time;
            oldestKey = e.key;
          }
        }
        if (oldestKey != null) _byKey.remove(oldestKey);
      }
      _byKey[obs.dedupeKey] = obs;
      accepted++;
      return obs;
    } catch (_) {
      parseErrors++;
      return null;
    }
  }

  static double? _bounded(double? v, double lo, double hi) =>
      (v != null && v >= lo && v <= hi) ? v : null;

  void _prune(DateTime nowUtc) {
    final cutoff =
        nowUtc.subtract(Duration(seconds: windowSeconds));
    _byKey.removeWhere((_, o) => o.time.isBefore(cutoff));
  }

  List<CooperativeObservation> fresh(DateTime now) {
    final nowUtc = now.toUtc();
    _prune(nowUtc);
    return _byKey.values.where((o) => !o.time.isAfter(nowUtc)).toList();
  }

  int countFor(CoopFeed feed, DateTime now) =>
      fresh(now).where((o) => o.feed == feed).length;

  /// Drop observations from feeds the operator just disabled:
  /// off means off, immediately (B1 precedent).
  void retainFeeds(Set<CoopFeed> enabled) {
    _byKey.removeWhere((_, o) => !enabled.contains(o.feed));
  }

  /// Best coincidence for one Outride track position, or null.
  /// One vote total from this lane; identities in
  /// [excludeIdentities] (already counted by another path) and
  /// flagged/suspicious/spoofed claims earn nothing.
  ({CooperativeObservation obs, double distanceM, double freshness01})?
      bestCoincidence({
    required double lat,
    required double lon,
    required DateTime now,
    required double radiusM,
    Set<String> excludeIdentities = const {},
    Set<CoopFeed>? enabledFeeds,
  }) {
    final nowUtc = now.toUtc();
    _prune(nowUtc);
    ({CooperativeObservation obs, double distanceM, double freshness01})?
        best;
    final blocked = blockedIdentities(nowUtc);
    for (final o in _byKey.values) {
      if (enabledFeeds != null && !enabledFeeds.contains(o.feed)) {
        continue;
      }
      if (!o.trust.earnsCorroboration) continue;
      if (o.identityClaim != null &&
          blocked.contains(o.identityClaim)) {
        continue;
      }
      if (o.identityClaim != null &&
          excludeIdentities.contains(o.identityClaim)) {
        continue;
      }
      final age = nowUtc.difference(o.time);
      if (age.isNegative) continue;
      final freshness =
          1.0 - age.inMicroseconds / (windowSeconds * 1000000);
      if (freshness <= 0) continue;
      final d = haversineM(lat, lon, o.lat, o.lon);
      if (d > radiusM) continue;
      if (best == null || freshness > best.freshness01) {
        best = (obs: o, distanceM: d, freshness01: freshness);
      }
    }
    return best;
  }

  void clear() {
    _byKey.clear();
    grader.clear();
    _trustBlockedAt.clear();
  }
}

/// Hub listener wiring: register only while a feed is enabled.
class CooperativeFeedService {
  CooperativeFeedService(this.store);

  final CooperativeFeedStore store;
  Set<CoopFeed> enabledFeeds = const {};
  bool _listening = false;
  void Function()? onUpdate;

  bool get listening => _listening;

  void _onDatagram(String text) {
    if (enabledFeeds.isEmpty) return;
    if (store.ingest(text, enabledFeeds: enabledFeeds) != null) {
      onUpdate?.call();
    }
  }

  Future<void> configure(Set<CoopFeed> feeds) async {
    enabledFeeds = feeds;
    store.retainFeeds(feeds);
    if (feeds.isNotEmpty && !_listening) {
      _listening = true;
      await NodeUdpHub.ensureListening(_onDatagram);
    } else if (feeds.isEmpty && _listening) {
      _listening = false;
      NodeUdpHub.release(_onDatagram);
      store.clear();
    }
  }

  void dispose() {
    if (_listening) {
      _listening = false;
      NodeUdpHub.release(_onDatagram);
    }
  }
}
