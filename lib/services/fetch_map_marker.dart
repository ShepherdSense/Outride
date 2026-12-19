/// Fetch ball map marker: position, distance, and bearing for
/// search-and-rescue use at 2-3 km.
///
/// Honest by construction: no GPS fix, no coordinates, no map
/// origin, or a report older than [fetchMarkerMaxAge] means NO
/// marker — never a guessed or stale-forever position. A marker
/// older than [fetchMarkerStaleAfter] is labelled STALE with its
/// age. Distance/bearing are geodesic (haversine / initial
/// bearing) from the reference point (live operator fix when one
/// exists, else the defended point) and are null when no honest
/// reference exists.
library;

import 'dart:math' as math;

import '../models/fetch_event.dart';
import 'gps_positioning.dart';

/// Reports older than this stop being a marker at all. Matches
/// FetchDriver.maxAge: the ball heartbeats every 10 s, so ten
/// silent minutes means disconnected, not "still there".
const Duration fetchMarkerMaxAge = Duration(minutes: 10);

/// Older than this, the marker is labelled STALE with its age.
const Duration fetchMarkerStaleAfter = Duration(seconds: 60);

class FetchMapMarker {
  const FetchMapMarker({
    required this.x,
    required this.y,
    required this.lat,
    required this.lon,
    required this.age,
    required this.untrusted,
    this.ballId = 'fetch',
    this.primary = true,
    this.meshed = false,
    this.distanceM,
    this.bearingDeg,
    this.referenceLabel,
    this.referenceX,
    this.referenceY,
  });

  /// Field-local meters east/north of the display origin.
  final double x;
  final double y;
  final double lat;
  final double lon;

  /// Age of the position report when the marker was built.
  final Duration age;

  /// True when the report arrived over unauthenticated LR20 LoRa.
  final bool untrusted;

  /// Ball identity; [primary] draws purple, meshed others green.
  final String ballId;
  final bool primary;
  final bool meshed;

  /// Geodesic distance/bearing from the reference, when known.
  final double? distanceM;
  final double? bearingDeg;

  /// 'YOU' (live operator fix) or 'DEFENDED'.
  final String? referenceLabel;

  /// Reference in field meters, for the connecting line.
  final double? referenceX;
  final double? referenceY;

  bool get stale => age > fetchMarkerStaleAfter;

  String get distanceLabel {
    final d = distanceM;
    if (d == null) return '';
    return d >= 1000
        ? '${(d / 1000).toStringAsFixed(d >= 10000 ? 1 : 2)} KM'
        : '${d.toStringAsFixed(0)} M';
  }

  String get bearingLabel {
    final b = bearingDeg;
    if (b == null) return '';
    const dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    final dir = dirs[((b + 22.5) % 360 ~/ 45)];
    final r = b.round() % 360;
    return '${r.toString().padLeft(3, '0')}° $dir';
  }

  String get ageLabel {
    final s = age.inSeconds;
    if (s < 60) return '${s}S AGO';
    return '${age.inMinutes}M AGO';
  }

  /// One-line marker label, e.g.
  /// 'FETCH · 2.41 KM · 045° NE FROM YOU · 12S AGO'.
  String get label {
    final parts = <String>[primary ? 'FETCH' : 'FETCH-${ballId.toUpperCase()}'];
    if (meshed && !primary) parts.add('MESHED');
    if (distanceM != null && bearingDeg != null) {
      parts.add('$distanceLabel · $bearingLabel FROM $referenceLabel');
    }
    if (stale) parts.add('STALE $ageLabel');
    if (untrusted) parts.add('UNTRUSTED');
    return parts.join(' · ');
  }

  @override
  bool operator ==(Object other) =>
      other is FetchMapMarker &&
      x == other.x &&
      y == other.y &&
      lat == other.lat &&
      lon == other.lon &&
      // Age in whole seconds: sub-second rebuilds must not force
      // a repaint, but the STALE/age label must stay current.
      (stale ? age.inMinutes : 0) == (other.stale ? other.age.inMinutes : 0) &&
      untrusted == other.untrusted &&
      ballId == other.ballId &&
      primary == other.primary &&
      meshed == other.meshed &&
      distanceM == other.distanceM &&
      bearingDeg == other.bearingDeg &&
      referenceLabel == other.referenceLabel &&
      referenceX == other.referenceX &&
      referenceY == other.referenceY;

  @override
  int get hashCode => Object.hash(x, y, lat, lon, age.inSeconds,
      untrusted, ballId, primary, meshed, distanceM, bearingDeg, stale ? age.inMinutes : 0);
}

/// Builds the marker, or null when there is no honest position to
/// plot. [reference] is WGS84; pass the live operator fix when one
/// exists, else the defended point, else null.
FetchMapMarker? buildFetchMapMarker({
  required FetchGpsStatus? gps,
  required GpsOrigin? origin,
  ({double lat, double lon})? reference,
  String? referenceLabel,
  bool untrusted = false,
  bool primary = true,
  DateTime? now,
}) {
  if (gps == null || origin == null) return null;
  if (!gps.gpsFix || gps.lat == null || gps.lon == null) return null;
  final lat = gps.lat!, lon = gps.lon!;
  if (!lat.isFinite || !lon.isFinite) return null;
  if (lat.abs() > 90 || lon.abs() > 180) return null;
  if (lat == 0 && lon == 0) return null;
  final at = now ?? DateTime.now();
  if (gps.receivedAt.isAfter(at.add(const Duration(seconds: 60)))) {
    return null; // future-dated report: not fresh, not honest
  }
  var age = at.difference(gps.receivedAt);
  if (age.isNegative) age = Duration.zero;
  if (age > fetchMarkerMaxAge) return null;

  final m = latLonToMeters(lat, lon, origin.lat, origin.lon);
  double? distanceM, bearingDeg, refX, refY;
  String? refLabel;
  if (reference != null &&
      reference.lat.isFinite &&
      reference.lon.isFinite &&
      reference.lat.abs() <= 90 &&
      reference.lon.abs() <= 180 &&
      !(reference.lat == 0 && reference.lon == 0)) {
    distanceM = haversineM(reference.lat, reference.lon, lat, lon);
    bearingDeg = distanceM < 5
        ? null
        : initialBearingDeg(reference.lat, reference.lon, lat, lon);
    final rm =
        latLonToMeters(reference.lat, reference.lon, origin.lat, origin.lon);
    refX = rm.x;
    refY = rm.y;
    refLabel = referenceLabel ?? 'DEFENDED';
  }
  return FetchMapMarker(
    x: m.x,
    y: m.y,
    lat: lat,
    lon: lon,
    age: age,
    untrusted: untrusted,
    ballId: gps.ballId,
    primary: primary,
    meshed: gps.meshed,
    distanceM: distanceM,
    bearingDeg: bearingDeg,
    referenceLabel: refLabel,
    referenceX: refX,
    referenceY: refY,
  );
}

/// Why there is no marker, for the map status line. Null when a
/// marker exists or no Fetch driver is added (nothing to say).
String? fetchMapStatus({
  required bool hasDriver,
  required FetchGpsStatus? gps,
  required GpsOrigin? origin,
  required FetchMapMarker? marker,
  DateTime? now,
}) {
  if (!hasDriver) return null;
  if (marker != null) return marker.label;
  if (gps == null) return 'FETCH: NO REPORT YET — NO MARKER';
  final at = now ?? DateTime.now();
  if (at.difference(gps.receivedAt) > fetchMarkerMaxAge) {
    return 'FETCH: NO RECENT POSITION — NO MARKER';
  }
  if (!gps.gpsFix || gps.lat == null || gps.lon == null) {
    return 'FETCH: NO GPS POSITION — NO MARKER';
  }
  if (origin == null) return 'FETCH: POSITION KNOWN — NO MAP ORIGIN';
  return 'FETCH: NO POSITION — NO MARKER';
}

double haversineM(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371008.8;
  final p1 = lat1 * math.pi / 180, p2 = lat2 * math.pi / 180;
  final dp = (lat2 - lat1) * math.pi / 180;
  final dl = (lon2 - lon1) * math.pi / 180;
  final a = math.sin(dp / 2) * math.sin(dp / 2) +
      math.cos(p1) * math.cos(p2) * math.sin(dl / 2) * math.sin(dl / 2);
  return 2 * r * math.asin(math.min(1, math.sqrt(a)));
}

/// Initial great-circle bearing, degrees clockwise from north.
double initialBearingDeg(
    double lat1, double lon1, double lat2, double lon2) {
  final p1 = lat1 * math.pi / 180, p2 = lat2 * math.pi / 180;
  final dl = (lon2 - lon1) * math.pi / 180;
  final y = math.sin(dl) * math.cos(p2);
  final x =
      math.cos(p1) * math.sin(p2) - math.sin(p1) * math.cos(p2) * math.cos(dl);
  return (math.atan2(y, x) * 180 / math.pi + 360) % 360;
}


/// One Meshtastic mesh link to draw (field meters both ends).
class MeshMapLink {
  const MeshMapLink(this.x1, this.y1, this.x2, this.y2, {this.label});
  final double x1, y1, x2, y2;
  final String? label;
  @override
  bool operator ==(Object other) =>
      other is MeshMapLink &&
      x1 == other.x1 && y1 == other.y1 &&
      x2 == other.x2 && y2 == other.y2 && label == other.label;
  @override
  int get hashCode => Object.hash(x1, y1, x2, y2, label);
}
