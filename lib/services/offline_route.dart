/// Offline route planning — honest scope.
///
/// What works with NO connectivity and NO downloaded routing
/// data: great-circle distance + initial bearing from the GPS
/// origin / defended point to a destination, computed on-device
/// from coordinates alone. GPS itself is satellite-based and
/// does not need the map pack, Wi-Fi, or cell service.
///
/// What does NOT work offline here: road turn-by-turn. That
/// needs a road-network routing dataset. Outride does not bundle
/// one (bite-size install, Jeremy Dec 15 2026) and an ArcGIS
/// `.tpkx` basemap package contains map tiles, not a routable
/// road network — so offline road routing is never faked.
/// Road distance/time comes from the online ArcGIS routing
/// service with the operator's key, and the UI labels which
/// kind of plan it is showing.
library;

import 'dart:math' as math;

import 'cooperative_feed.dart' show haversineM;

/// One offline (straight-line) route plan.
class OfflineRoutePlan {
  const OfflineRoutePlan({
    required this.distanceKm,
    required this.bearingDeg,
    required this.compass,
  });

  /// Great-circle distance, km.
  final double distanceKm;

  /// Initial bearing, degrees clockwise from true north.
  final double bearingDeg;

  /// 16-point compass label for [bearingDeg] (N, NNE, NE, …).
  final String compass;

  /// Rough straight-line time at [kmh]. An estimate for
  /// planning only — terrain and roads make real travel longer.
  double minutesAt(double kmh) =>
      kmh <= 0 ? double.infinity : distanceKm / kmh * 60;

  String get summary {
    if (distanceKm < 0.001) {
      return 'ALREADY AT THE DESTINATION (UNDER 1 M)';
    }
    final rounded = bearingDeg.round() % 360;
    return '${distanceKm.toStringAsFixed(distanceKm < 10 ? 2 : 1)} KM · '
        'BEARING $rounded° $compass (TRUE) · '
        'STRAIGHT LINE, NOT A ROAD ROUTE';
  }
}

const List<String> _compass16 = [
  'N',
  'NNE',
  'NE',
  'ENE',
  'E',
  'ESE',
  'SE',
  'SSE',
  'S',
  'SSW',
  'SW',
  'WSW',
  'W',
  'WNW',
  'NW',
  'NNW',
];

String compassPoint(double bearingDeg) {
  final b = ((bearingDeg % 360) + 360) % 360;
  return _compass16[((b + 11.25) / 22.5).floor() % 16];
}

/// Initial great-circle bearing from point 1 to point 2,
/// degrees clockwise from true north. Pure.
double initialBearingDeg(double lat1, double lon1, double lat2, double lon2) {
  final p1 = lat1 * math.pi / 180;
  final p2 = lat2 * math.pi / 180;
  final dl = (lon2 - lon1) * math.pi / 180;
  final y = math.sin(dl) * math.cos(p2);
  final x =
      math.cos(p1) * math.sin(p2) - math.sin(p1) * math.cos(p2) * math.cos(dl);
  final deg = math.atan2(y, x) * 180 / math.pi;
  return ((deg % 360) + 360) % 360;
}

/// Builds an offline plan, or null for invalid coordinates.
/// No network, no key, no pack required — GPS coordinates in,
/// bearing/distance out.
OfflineRoutePlan? planOfflineRoute({
  required double fromLat,
  required double fromLon,
  required double toLat,
  required double toLon,
}) {
  bool ok(double lat, double lon) =>
      lat.isFinite &&
      lon.isFinite &&
      lat >= -90 &&
      lat <= 90 &&
      lon >= -180 &&
      lon <= 180;
  if (!ok(fromLat, fromLon) || !ok(toLat, toLon)) return null;
  final bearing = initialBearingDeg(fromLat, fromLon, toLat, toLon);
  return OfflineRoutePlan(
    distanceKm: haversineM(fromLat, fromLon, toLat, toLon) / 1000,
    bearingDeg: bearing,
    compass: compassPoint(bearing),
  );
}
