/// Map-meters <-> WGS84 projection via the map's GPS anchor.
///
/// The exact inverse of the equirectangular `latLonToMeters` in
/// gps_positioning.dart (110540 m/deg latitude; 111320*cos(lat0) m/deg
/// longitude). Accurate to centimeters over field-sized areas (a few
/// hundred meters); do not use it across kilometers.
///
/// Pure Dart — no Flutter dependencies.
library;

import 'dart:math' as math;

/// Meters per degree of latitude (matches gps_positioning.dart).
const double kMetersPerDegLat = 110540.0;

/// Meters per degree of longitude at the equator (matches
/// gps_positioning.dart); scaled by cos(origin latitude).
const double kMetersPerDegLonEquator = 111320.0;

/// Field-local X/Y (x east, y north, meters) <-> (lat, lon) degrees,
/// anchored on the map's GPS origin.
class GeoProjection {
  GeoProjection({required this.originLat, required this.originLon});

  final double originLat;
  final double originLon;

  double get metersPerDegLon =>
      kMetersPerDegLonEquator * math.cos(originLat * math.pi / 180.0);

  /// Map meters -> WGS84. Exact inverse of [latLonToMeters].
  ({double lat, double lon}) metersToLatLon(double xEast, double yNorth) {
    return (
      lat: originLat + yNorth / kMetersPerDegLat,
      lon: originLon + xEast / metersPerDegLon,
    );
  }

  /// WGS84 -> map meters. Mirrors gps_positioning.dart's
  /// `latLonToMeters` against this projection's origin.
  ({double x, double y}) latLonToMeters(double lat, double lon) {
    return (
      x: (lon - originLon) * metersPerDegLon,
      y: (lat - originLat) * kMetersPerDegLat,
    );
  }
}

/// USGS coverage check for an area-pack center (generous US bbox:
/// CONUS + Alaska + Hawaii + Puerto Rico / USVI, plus the Aleutian
/// antimeridian crossing). USGS Topo/Imagery cover the US only — a
/// pack centered outside this box fetches nothing, so the UI
/// refuses the download instead of failing tile-by-tile.
/// Generous on purpose: a legitimate pack near the border must
/// never be blocked (PR's east edge is −65.6°, USVI reaches
/// −64.7°, Attu is +179.7°).
bool usgsCovers(double lat, double lon) {
  if (lat < 17.0 || lat > 72.0) return false;
  if (lon >= -180.0 && lon <= -64.0) return true;
  // Aleutians east of the antimeridian (Attu is +179.7°).
  if (lon >= 179.0 && lon <= 180.0) return true;
  return false;
}

/// Best tile zoom for a view: the largest zoom whose tiles are at
/// least as detailed as the screen (tile meters-per-pixel >= view
/// meters-per-pixel), clamped to the zooms a pack actually holds.
/// Below the pack's min zoom there is nothing to show; above its max
/// zoom the tiles stretch (honest, and the UI says so).
int bestZoomForView({
  required double viewMetersPerPixel,
  required double latitude,
  required int minZoom,
  required int maxZoom,
}) {
  var best = minZoom;
  for (var z = minZoom; z <= maxZoom; z++) {
    if (tileMetersPerPixel(z, latitude) >= viewMetersPerPixel) {
      best = z;
    } else {
      break;
    }
  }
  return best;
}

/// Meters on the ground per tile pixel at [zoom] and [latitude]
/// (Web-Mercator, 256 px tiles). At lat 35 a z16 tile pixel is
/// ~1.96 m — the finest USGS tile there is (z17 404s).
double tileMetersPerPixel(int zoom, double latitude) =>
    156543.03392 * math.cos(latitude * math.pi / 180.0) / (1 << zoom);

/// View scale (screen px per ground meter) at which one tile pixel
/// is exactly one screen pixel at [zoom] and [latitude] — the true
/// 1:1 tile scale. At lat 35, z16: ~0.51 px/m. A field map fits an
/// ~80–160 m field across the screen at ~6–50 px/m, i.e. 12–100x
/// finer than the tile raster, so at field zoom every tile pixel
/// covers dozens of screen pixels: heavy pixelation is inherent
/// to the view scale, not a placement bug. Crisp tiles need the
/// view at (or near) this scale — that is what the maps' 1:1
/// controls set (see [mapZoomForTileOneToOne]).
double tileNativeScalePxPerMeter(int zoom, double latitude) =>
    1 / tileMetersPerPixel(zoom, latitude);

/// Screen pixels per tile pixel at a view scale: 1.0 is crisp 1:1,
/// > 1 is stretched (a z16 tile at a 12 px/m field view renders
/// at ~23x — each tile pixel ~23 screen px). Pure function so the
/// status line and the 1:1 controls share one definition of the
/// render scale, and tests can pin it.
double tileRenderScale({
  required double viewScalePxPerMeter,
  required int zoom,
  required double latitude,
}) =>
    viewScalePxPerMeter * tileMetersPerPixel(zoom, latitude);

/// Map-zoom multiplier (relative to a fit-at-zoom-1 transform)
/// that puts the view at the tile-native 1:1 scale for [tileZoom]
/// at [latitude]: `fitScale * result == tileNativeScale`. Returns
/// 1.0 when the fit scale is unusable, so the caller keeps the
/// plain fit view instead of dividing by zero.
double mapZoomForTileOneToOne({
  required double fitScalePxPerMeter,
  required int tileZoom,
  required double latitude,
}) {
  if (fitScalePxPerMeter <= 0 || !fitScalePxPerMeter.isFinite) return 1.0;
  return tileNativeScalePxPerMeter(tileZoom, latitude) /
      fitScalePxPerMeter;
}

/// Slippy tile coord for [lat]/[lon] at [zoom].
({int x,int y,int z}) latLonToTile(double lat,double lon,int zoom){
 zoom=zoom.clamp(0,22); final n=1<<zoom; final latRad=lat*math.pi/180;
 final x=((lon+180)/360*n).floor().clamp(0,n-1);
 final y=((1-math.log(math.tan(latRad)+1/math.cos(latRad))/math.pi)/2*n).floor().clamp(0,n-1);
 return (x:x,y:y,z:zoom);
}
