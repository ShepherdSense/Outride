/// MapLibre basemap (Jeremy, Dec 18: pull the old map out, replace
/// with MapLibre). Native Texture rendering on Windows + Android, so
/// the floating glass tiles/panels compose over it like any widget.
///
/// The sensing overlay (RTI, tracks, nodes) stays the field painter
/// on top; this layer is camera-synced to the field transform
/// (north-up, pitch 0) so overlay and basemap align. Gestures are
/// off here — the overlay owns pan/zoom.
///
/// Main screen: whole-CONUS satellite first, exact GPS marked; once
/// a fix/follow lands the field view takes over. SAT = USGS
/// Imagery, TOPO = USGS Topo (contours baked in). Hillshade from
/// Terrarium DEM over both. Native MapLibre has no 3D terrain mesh
/// (hillshade + pitch only); true terrain/viewshed would be Cesium.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:maplibre/maplibre.dart';
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart';

import '../services/geo_projection.dart';
import '../utils/field_map_transform.dart';

enum BasemapKind { satellite, topo }

/// Shared SAT/TOPO choice (survives tab switches).
final ValueNotifier<BasemapKind> basemapKind =
    ValueNotifier(BasemapKind.satellite);

const _usgsImagery =
    'https://basemap.nationalmap.gov/arcgis/rest/services/USGSImageryOnly/MapServer/tile/{z}/{y}/{x}';
const _usgsTopo =
    'https://basemap.nationalmap.gov/arcgis/rest/services/USGSTopo/MapServer/tile/{z}/{y}/{x}';
const _terrariumDem =
    'https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{z}/{x}/{y}.png';

/// Style JSON for [kind]. Also written to a file for offline
/// region downloads (OfflineManager needs a style URL).
String maplibreStyleJson(BasemapKind kind) => jsonEncode({
      'version': 8,
      'name': 'outride-${kind.name}',
      'sources': {
        'base': {
          'type': 'raster',
          'tiles': [kind == BasemapKind.satellite ? _usgsImagery : _usgsTopo],
          'tileSize': 256,
          'minzoom': 0,
          'maxzoom': 16,
          'attribution': 'USGS The National Map',
        },
        'dem': {
          'type': 'raster-dem',
          'tiles': [_terrariumDem],
          'tileSize': 256,
          'minzoom': 0,
          'maxzoom': 15,
          'encoding': 'terrarium',
          'attribution': 'Terrain Tiles (AWS Open Data)',
        },
      },
      'layers': [
        {
          'id': 'bg',
          'type': 'background',
          'paint': {'background-color': '#0b0e11'}
        },
        {'id': 'base', 'type': 'raster', 'source': 'base'},
        {
          'id': 'hillshade',
          'type': 'hillshade',
          'source': 'dem',
          'paint': {
            'hillshade-exaggeration': 0.45,
            'hillshade-shadow-color': '#000000',
            'hillshade-highlight-color': '#ffffff',
            'hillshade-accent-color': '#000000',
          }
        },
      ],
    });

/// Zoom for a field scale (screen px per meter) at [lat].
double zoomForScale(double pxPerMeter, double lat) {
  final mpp = 1 / pxPerMeter;
  final z = math.log(78271.51696 * math.cos(lat * math.pi / 180) / mpp) /
      math.ln2;
  return z.clamp(0, 22);
}

/// CONUS framing zoom for a viewport [width] px wide.
double conusZoom(double width, [double height = 600]) {
  // CONUS lon span ~59 deg = 0.164 world width; lat span ~25 deg
  // Mercator ~0.10 world height. Fit both, portrait included.
  final zw = math.log(width / (512 * 0.164)) / math.ln2;
  final zh = math.log(height / (512 * 0.10)) / math.ln2;
  return math.min(zw, zh).clamp(1.5, 5.2);
}

class MapLibreBasemap extends StatelessWidget {
  const MapLibreBasemap({
    super.key,
    required this.size,
    this.transform,
    this.originLat,
    this.originLon,
    this.gpsLat,
    this.gpsLon,
    this.gpsAccuracyM,
    this.conus = false,
  });

  final Size size;
  final FieldMapTransform? transform;
  final double? originLat;
  final double? originLon;

  /// Exact live GPS fix, marked in CONUS mode (field mode the
  /// painter draws the operator marker).
  final double? gpsLat;
  final double? gpsLon;
  final double? gpsAccuracyM;

  /// Whole-CONUS satellite framing (main screen before a fix).
  final bool conus;

  CameraPosition get _camera {
    if (conus || transform == null || originLat == null) {
      return CameraPosition(
        center: const Geographic(lon: -96.5, lat: 39.5),
        zoom: conusZoom(size.width, size.height),
        bearing: 0,
        pitch: 0,
      );
    }
    final tr = transform!;
    final cx = tr.toWorldX(size.width / 2);
    final cy = tr.toWorldY(size.height / 2);
    final ll = GeoProjection(originLat: originLat!, originLon: originLon!)
        .metersToLatLon(cx, cy);
    return CameraPosition(
      center: Geographic(lon: ll.lon, lat: ll.lat),
      zoom: zoomForScale(tr.scale, ll.lat),
      bearing: 0,
      pitch: 0,
    );
  }

  /// Screen position of the GPS fix in CONUS framing (Mercator).
  Offset? get _gpsScreen {
    if (!conus || gpsLat == null || gpsLon == null) return null;
    final cam = _camera;
    final world = 512 * math.pow(2, cam.zoom).toDouble();
    double mx(double lon) => (lon + 180) / 360 * world;
    double my(double lat) {
      final s = math.sin(lat * math.pi / 180).clamp(-0.9999, 0.9999);
      return (0.5 - math.log((1 + s) / (1 - s)) / (4 * math.pi)) * world;
    }

    return Offset(
      size.width / 2 + mx(gpsLon!) - mx(cam.center.lon),
      size.height / 2 + my(gpsLat!) - my(cam.center.lat),
    );
  }

  static bool? _supportedCache;
  static bool get _supported {
    if (_supportedCache != null) return _supportedCache!;
    try {
      MapLibrePlatform.instance.createWidgetState();
      _supportedCache = true;
    } on UnsupportedError {
      _supportedCache = false;
    }
    return _supportedCache!;
  }

  Widget _mapOrPlaceholder({
    required CameraPosition camera,
    required MapOptions options,
  }) {
    try {
      return MapLibreMap.withCamera(camera: camera, options: options);
    } on UnsupportedError {
      _supportedCache = false;
      return const ColoredBox(color: Color(0xFF0b0e11));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<BasemapKind>(
      valueListenable: basemapKind,
      builder: (context, kind, _) {
        final gps = _gpsScreen;
        return Stack(
          children: [
            Positioned.fill(
              child: _supported
                  ? _mapOrPlaceholder(
                camera: _camera,
                options: MapOptions(
                  style: MapStyle.json(maplibreStyleJson(kind)),
                  minZoom: 0,
                  maxZoom: 22,
                  maxPitch: 0,
                      gestures: const MapGestures.none(),
                    ),
                  )
                  : const ColoredBox(color: Color(0xFF0b0e11)),
            ),
            if (gps != null)
              Positioned(
                left: gps.dx - 11,
                top: gps.dy - 11,
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFF22D3EE).withValues(alpha: 0.25),
                    border: Border.all(
                        color: const Color(0xFF22D3EE), width: 2),
                  ),
                  child: const Center(
                    child: SizedBox(
                      width: 8,
                      height: 8,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Color(0xFF22D3EE),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            const Positioned(
              left: 8,
              bottom: 6,
              child: Text('USGS National Map · Terrain: Terrarium DEM',
                  style: TextStyle(fontSize: 9, color: Color(0xFFB8C4CC))),
            ),
            if (!_supported)
              const Positioned(
                left: 8,
                top: 8,
                child: Text('MAP UNAVAILABLE ON THIS PLATFORM',
                    style: TextStyle(fontSize: 11, color: Color(0xFFFFC857))),
              ),
            // SAT/TOPO glass pill — floating over the map, like the
            // rest of the glass tiles (Jeremy: do not remove them).
            Positioned(
              left: 8,
              bottom: 26,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: Container(
                  color: const Color(0xFF8A8F94).withValues(alpha: 0.22),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final k in BasemapKind.values)
                        TextButton(
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            minimumSize: const Size(0, 28),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            backgroundColor: kind == k
                                ? const Color(0xFF22D3EE)
                                    .withValues(alpha: 0.35)
                                : Colors.transparent,
                          ),
                          onPressed: () => basemapKind.value = k,
                          child: Text(
                            k == BasemapKind.satellite ? 'SAT' : 'TOPO',
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
