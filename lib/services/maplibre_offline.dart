/// MapLibre offline auto-download (Jeremy, Dec 18): on launch with
/// internet + GPS, download the current area for BOTH basemaps
/// (USGS imagery + USGS topo, each with DEM hillshade tiles from
/// the style) so the map works offline either way. Deduped by
/// area+kind; honest status, never claims saved until complete.
/// Per-tile resource errors are non-fatal notifications from
/// MapLibre — they do not stop the download.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:maplibre/maplibre.dart';
import 'package:path_provider/path_provider.dart';

import '../widgets/maplibre_basemap.dart';

enum MapOfflineState { idle, downloading, saved, failed, unsupported }

class MapLibreOffline {
  MapLibreOffline._();
  static final MapLibreOffline instance = MapLibreOffline._();

  final ValueNotifier<MapOfflineState> state =
      ValueNotifier(MapOfflineState.idle);
  bool _busy = false;
  double? _doneLat;
  double? _doneLon;

  String get label => switch (state.value) {
        MapOfflineState.saved => 'MAP SAVED OFFLINE (SAT+TOPO)',
        MapOfflineState.downloading => 'MAP DOWNLOADING',
        MapOfflineState.failed => 'MAP DOWNLOAD FAILED',
        MapOfflineState.unsupported => 'MAP: OFFLINE N/A',
        MapOfflineState.idle => 'MAP OFFLINE: NOT DOWNLOADED YET',
      };

  Future<void> ensureArea(double lat, double lon) async {
    if (_busy) return;
    if (_doneLat != null &&
        (lat - _doneLat!).abs() < 0.02 &&
        (lon - _doneLon!).abs() < 0.02) {
      state.value = MapOfflineState.saved;
      return;
    }
    if (kIsWeb || !OfflineManager.isSupported) {
      state.value = MapOfflineState.unsupported;
      return;
    }
    _busy = true;
    state.value = MapOfflineState.downloading;
    OfflineManager? mgr;
    try {
      final dir = await getApplicationDocumentsDirectory();
      mgr = await OfflineManager.createInstance();
      final regions = await mgr.listOfflineRegions();
      var anyFailed = false;
      for (final kind in BasemapKind.values) {
        final done = await _regionComplete(mgr, regions, lat, lon, kind);
        if (done) continue;
        final styleFile =
            File('${dir.path}/outride-maplibre-${kind.name}.json');
        await styleFile.writeAsString(maplibreStyleJson(kind));
        const dLat = 0.02;
        final dLon =
            0.02 / math.cos(lat * math.pi / 180).abs().clamp(0.2, 1.0);
        final completer = Completer<bool>();
        final sub = mgr
            .downloadRegion(
              definition: OfflineTilePyramidRegionDefinition(
                bounds: GeoBox(
                  west: (lon - dLon).clamp(-180, 180),
                  south: (lat - dLat).clamp(-85, 85),
                  east: (lon + dLon).clamp(-180, 180),
                  north: (lat + dLat).clamp(-85, 85),
                ),
                styleUrl: styleFile.uri.toString(),
                minZoom: 10,
                maxZoom: 16,
                pixelRatio: 1,
              ),
              metadata: {
                'name': 'CURRENT LOCATION',
                'kind': kind.name,
                'lat': lat,
                'lon': lon,
              },
            )
            .listen(
              (p) {
                if (p.downloadCompleted && !completer.isCompleted) {
                  completer.complete(true);
                }
              },
              onError: (Object e) {
                // Resource errors are retry notifications, not fatal.
                if (e is OfflineResourceException) return;
                if (!completer.isCompleted) completer.complete(false);
              },
              onDone: () {
                if (!completer.isCompleted) completer.complete(false);
              },
            );
        final ok = await completer.future
            .timeout(const Duration(minutes: 10), onTimeout: () => false);
        await sub.cancel();
        if (!ok) anyFailed = true;
      }
      if (anyFailed) {
        state.value = MapOfflineState.failed;
        return;
      }
      _doneLat = lat;
      _doneLon = lon;
      state.value = MapOfflineState.saved;
    } catch (_) {
      state.value = MapOfflineState.failed;
    } finally {
      mgr?.dispose();
      _busy = false;
    }
  }

  Future<bool> _regionComplete(OfflineManager mgr,
      List<OfflineRegion> regions, double lat, double lon,
      BasemapKind kind) async {
    for (final r in regions) {
      if (r.metadata['kind'] != kind.name) continue;
      final b = r.definition.bounds;
      if (lat >= b.south && lat <= b.north && lon >= b.west && lon <= b.east) {
        final status = await mgr.getRegionStatus(regionId: r.id);
        if (status.complete) return true;
        // Incomplete duplicate from a failed attempt: delete so
        // retries don't accumulate regions.
        await mgr.deleteRegion(regionId: r.id);
      }
    }
    return false;
  }
}
