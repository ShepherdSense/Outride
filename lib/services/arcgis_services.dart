/// ArcGIS Location Platform REST services (Dec 14 2026,
/// Jeremy: worldwide, not US-only). Key-gated, OFF by
/// default: no key = no Esri request ever leaves the device,
/// and the keyless floor stays OpenStreetMap (worldwide).
/// USGS sources are US-only and labeled as such in the UI.
///
/// Elevation / Geocoding (unstored, forStorage=false) /
/// Routing: standard global endpoints, privileges
/// premium:user:elevation, premium:user:geocode:temporary,
/// premium:user:networkanalysis:routing. Results are shown
/// to the operator, never stored (unstored geocode terms).
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;


/// Outcome of one ArcGIS service call. [noKey] means NO request
/// was made (off by default); [serviceError] carries Esri's own
/// message when it sent one (ArcGIS often returns HTTP 200 with
/// an `error` object — that is an error, never a result).
enum ArcGisStatus { ok, noKey, invalidInput, noResult, serviceError }

class ArcGisResult<T> {
  const ArcGisResult(this.status, {this.value, this.message});
  final ArcGisStatus status;
  final T? value;
  final String? message;
  bool get ok => status == ArcGisStatus.ok && value != null;

  /// Plain operator line for a non-ok result. Never contains
  /// the API key.
  String get operatorMessage => switch (status) {
        ArcGisStatus.ok => 'OK',
        ArcGisStatus.noKey =>
          'ArcGIS is off — no API key saved. Add one in '
              'Settings (secure storage) to use elevation, '
              'geocoding, and routing. No request was sent.',
        ArcGisStatus.invalidInput =>
          message ?? 'That input is not valid for ArcGIS.',
        ArcGisStatus.noResult =>
          message ?? 'ArcGIS found nothing for that.',
        ArcGisStatus.serviceError =>
          'ArcGIS service error${message == null ? '' : ': $message'}. '
              'Check the key has the elevation / geocode-not-stored '
              '/ routing privileges and the device is online.',
      };
}

/// One place-search candidate (country, state/province, city…).
/// Display-only under unstored geocode terms: the UI shows it,
/// and a tap turns it into an operator-chosen export area
/// (padded + snapped) or a route destination in memory. The
/// candidate itself is never persisted.
class ArcGisPlace {
  const ArcGisPlace({
    required this.label,
    required this.addrType,
    required this.lat,
    required this.lon,
    this.north,
    this.south,
    this.west,
    this.east,
  });

  final String label;

  /// Esri Addr_type (Country, Region, City, …), '' if absent.
  final String addrType;
  final double lat;
  final double lon;

  /// Candidate extent in degrees, when Esri returned one.
  final double? north;
  final double? south;
  final double? west;
  final double? east;

  bool get hasExtent =>
      north != null && south != null && west != null && east != null;
}

/// Parses findAddressCandidates JSON into places. Pure.
List<ArcGisPlace> arcGisPlacesFromJson(Map<String, dynamic> json) {
  final out = <ArcGisPlace>[];
  final cands = json['candidates'];
  if (cands is! List) return out;
  for (final raw in cands) {
    if (raw is! Map) continue;
    final c = raw.cast<String, dynamic>();
    final locRaw = c['location'];
    final loc = locRaw is Map ? locRaw.cast<String, dynamic>() : null;
    final x = loc?['x'], y = loc?['y'];
    if (x is! num || y is! num) continue;
    final lat = y.toDouble(), lon = x.toDouble();
    if (!_validLatLon(lat, lon)) continue;
    final extRaw = c['extent'];
    final ext = extRaw is Map ? extRaw.cast<String, dynamic>() : null;
    double? numOrNull(Object? v) => v is num ? v.toDouble() : null;
    final attrsRaw = c['attributes'];
    final attrs =
        attrsRaw is Map ? attrsRaw.cast<String, dynamic>() : null;
    var north = numOrNull(ext?['ymax']);
    var south = numOrNull(ext?['ymin']);
    var west = numOrNull(ext?['xmin']);
    var east = numOrNull(ext?['xmax']);
    // Drop a partial/invalid extent rather than mixing it with
    // the point: caller falls back to an approximate point box.
    final extentOk = north != null &&
        south != null &&
        west != null &&
        east != null &&
        north.isFinite &&
        south.isFinite &&
        west.isFinite &&
        east.isFinite &&
        north >= south &&
        north <= 90 &&
        south >= -90 &&
        west >= -180 &&
        east <= 180;
    if (!extentOk) {
      north = south = west = east = null;
    }
    out.add(ArcGisPlace(
      label: '${c['address'] ?? ''}'.trim(),
      addrType: '${attrs?['Addr_type'] ?? ''}'.trim(),
      lat: lat,
      lon: lon,
      north: north,
      south: south,
      west: west,
      east: east,
    ));
  }
  return out.where((p) => p.label.isNotEmpty).toList();
}

bool _validLatLon(double lat, double lon) =>
    lat.isFinite && lon.isFinite && lat >= -90 && lat <= 90 &&
    lon >= -180 && lon <= 180;

/// Elevation / geocoding / routing client. Every call needs
/// the operator's key; without one it returns [ArcGisStatus.noKey]
/// and makes NO request. Geocoding is unstored
/// (forStorage=false): results are display-only, never saved.
class ArcGisServices {
  ArcGisServices({required this.apiKey, http.Client? client})
      : _client = client ?? http.Client();

  final String apiKey;
  final http.Client _client;

  bool get enabled => apiKey.trim().isNotEmpty;

  Map<String, String> get _headers => {
        'Authorization': 'Bearer ${apiKey.trim()}',
        'User-Agent': 'Outride/0.32 (ArcGIS location services)',
      };

  /// Shared GET + decode. Returns (json, errorResult).
  Future<(Map<String, dynamic>?, ArcGisResult<T>?)> _get<T>(
      Uri uri) async {
    try {
      final r = await _client
          .get(uri, headers: _headers)
          .timeout(const Duration(seconds: 15));
      Map<String, dynamic>? j;
      try {
        final decoded = jsonDecode(r.body);
        if (decoded is Map<String, dynamic>) j = decoded;
      } catch (_) {}
      final err = j?['error'];
      if (err is Map) {
        var msg = '${err['message'] ?? 'code ${err['code'] ?? r.statusCode}'}';
        // Defensive: never echo the key back, cap server text.
        final key = apiKey.trim();
        if (key.isNotEmpty) msg = msg.replaceAll(key, '[redacted]');
        if (msg.length > 200) msg = '${msg.substring(0, 200)}…';
        return (null, ArcGisResult<T>(ArcGisStatus.serviceError, message: msg));
      }
      if (r.statusCode != 200 || j == null) {
        return (
          null,
          ArcGisResult<T>(ArcGisStatus.serviceError,
              message: 'HTTP ${r.statusCode}')
        );
      }
      return (j, null);
    } catch (e) {
      return (
        null,
        ArcGisResult<T>(ArcGisStatus.serviceError,
            message: e is TimeoutException ? 'timed out' : 'unreachable')
      );
    }
  }

  /// Elevation in metres at a point, worldwide.
  Future<ArcGisResult<double>> elevationAtDetailed(
      double lat, double lon) async {
    if (!enabled) return const ArcGisResult(ArcGisStatus.noKey);
    if (!_validLatLon(lat, lon)) {
      return const ArcGisResult(ArcGisStatus.invalidInput,
          message: 'Latitude/longitude out of range.');
    }
    final uri = Uri.parse(
        'https://elevation-api.arcgis.com/arcgis/rest/services/'
        'elevation-service/v1/elevation/at-point'
        '?lon=$lon&lat=$lat&relativeTo=meanSeaLevel');
    final (j, err) = await _get<double>(uri);
    if (err != null) return err;
    final result = j!['result'];
    final v = j['elevation'] ??
        (result is Map ? result['elevation'] : null);
    if (v is! num) {
      return const ArcGisResult(ArcGisStatus.noResult,
          message: 'ArcGIS returned no elevation for that point.');
    }
    return ArcGisResult(ArcGisStatus.ok, value: v.toDouble());
  }

  Future<double?> elevationAt(double lat, double lon) async =>
      (await elevationAtDetailed(lat, lon)).value;

  /// Unstored geocode: place name -> coordinates. Result is
  /// for immediate display only (temporary privilege terms).
  Future<ArcGisResult<({double lat, double lon, String label})>>
      geocodeDetailed(String place) async {
    if (!enabled) return const ArcGisResult(ArcGisStatus.noKey);
    if (place.trim().isEmpty) {
      return const ArcGisResult(ArcGisStatus.invalidInput,
          message: 'Name a place to geocode.');
    }
    if (place.trim().length > 160) {
      return const ArcGisResult(ArcGisStatus.invalidInput,
          message: 'Place name too long (160 chars max).');
    }
    final uri = Uri.parse(
        'https://geocode-api.arcgis.com/arcgis/rest/services/World/'
        'GeocodeServer/findAddressCandidates'
        '?SingleLine=${Uri.encodeQueryComponent(place.trim())}'
        '&forStorage=false&maxLocations=1&f=json');
    final (j, err) =
        await _get<({double lat, double lon, String label})>(uri);
    if (err != null) return err;
    final cands = j!['candidates'] as List?;
    if (cands == null || cands.isEmpty) {
      return ArcGisResult(ArcGisStatus.noResult,
          message: 'ArcGIS found no match for "${place.trim()}".');
    }
    final first = cands.first;
    if (first is! Map) {
      return const ArcGisResult(ArcGisStatus.serviceError,
          message: 'malformed geocode response');
    }
    final c = first.cast<String, dynamic>();
    final locRaw = c['location'];
    final loc = locRaw is Map ? locRaw.cast<String, dynamic>() : null;
    final x = loc?['x'], y = loc?['y'];
    if (x is! num || y is! num || !_validLatLon(y.toDouble(), x.toDouble())) {
      return const ArcGisResult(ArcGisStatus.noResult,
          message: 'ArcGIS returned a match without usable coordinates.');
    }
    return ArcGisResult(ArcGisStatus.ok,
        value: (
          lat: y.toDouble(),
          lon: x.toDouble(),
          label: '${c['address'] ?? place.trim()}',
        ));
  }

  Future<({double lat, double lon, String label})?> geocode(
          String place) async =>
      (await geocodeDetailed(place)).value;


  /// Place search for the worldwide pack picker: countries,
  /// states/provinces, cities — every country, one search bar.
  /// Unstored (forStorage=false), explicit operator search only;
  /// nothing is fetched while typing or on screen open.
  Future<ArcGisResult<List<ArcGisPlace>>> searchPlacesDetailed(
      String query) async {
    if (!enabled) return const ArcGisResult(ArcGisStatus.noKey);
    final q = query.trim();
    if (q.isEmpty) {
      return const ArcGisResult(ArcGisStatus.invalidInput,
          message: 'Type a country, state/province, or place.');
    }
    if (q.length > 160) {
      return const ArcGisResult(ArcGisStatus.invalidInput,
          message: 'Search text too long (160 chars max).');
    }
    final uri = Uri.parse(
        'https://geocode-api.arcgis.com/arcgis/rest/services/World/'
        'GeocodeServer/findAddressCandidates'
        '?SingleLine=${Uri.encodeQueryComponent(q)}'
        '&forStorage=false&maxLocations=8'
        '&outFields=Addr_type&f=json');
    final (j, err) = await _get<List<ArcGisPlace>>(uri);
    if (err != null) return err;
    final places = arcGisPlacesFromJson(j!);
    if (places.isEmpty) {
      return ArcGisResult(ArcGisStatus.noResult,
          message: 'ArcGIS found no match for "$q".');
    }
    return ArcGisResult(ArcGisStatus.ok, value: places);
  }

  /// Simple route summary between two points (worldwide
  /// road network where Esri has coverage).
  Future<ArcGisResult<({double km, double minutes})>> routeDetailed(
      double fromLat, double fromLon, double toLat, double toLon) async {
    if (!enabled) return const ArcGisResult(ArcGisStatus.noKey);
    if (!_validLatLon(fromLat, fromLon) || !_validLatLon(toLat, toLon)) {
      return const ArcGisResult(ArcGisStatus.invalidInput,
          message: 'Route endpoints out of range.');
    }
    final stops = '$fromLon,$fromLat;$toLon,$toLat';
    final uri = Uri.parse(
        'https://route-api.arcgis.com/arcgis/rest/services/World/'
        'Route/NAServer/Route_World/solve'
        '?stops=${Uri.encodeQueryComponent(stops)}'
        '&returnDirections=false&f=json');
    final (j, err) = await _get<({double km, double minutes})>(uri);
    if (err != null) return err;
    final routesRaw = j!['routes'];
    final routes =
        routesRaw is Map ? routesRaw.cast<String, dynamic>() : null;
    final featuresRaw = routes?['features'];
    final features = featuresRaw is List ? featuresRaw : null;
    if (features == null || features.isEmpty) {
      return const ArcGisResult(ArcGisStatus.noResult,
          message: 'ArcGIS found no road route between those points.');
    }
    final firstFeature = features.first;
    final attrsRaw =
        firstFeature is Map ? firstFeature['attributes'] : null;
    final attrs =
        attrsRaw is Map ? attrsRaw.cast<String, dynamic>() : null;
    final kmRaw = attrs?['Total_Kilometers'];
    final minRaw = attrs?['Total_TravelTime'];
    final km = kmRaw is num ? kmRaw.toDouble() : null;
    final min = minRaw is num ? minRaw.toDouble() : null;
    if (km == null ||
        min == null ||
        !km.isFinite ||
        !min.isFinite ||
        km < 0 ||
        min < 0) {
      return const ArcGisResult(ArcGisStatus.noResult,
          message: 'ArcGIS route had no distance/time summary.');
    }
    return ArcGisResult(ArcGisStatus.ok, value: (km: km, minutes: min));
  }

  Future<({double km, double minutes})?> route(
          double fromLat, double fromLon, double toLat, double toLon) async =>
      (await routeDetailed(fromLat, fromLon, toLat, toLon)).value;
}

/// ArcGIS key in secure storage (never in settings JSON).
abstract class ArcGisKeyStore {
  static const _secure = FlutterSecureStorage();
  static const keyName = 'arcgis_api_key';
  static Future<String> load() async {
    try { return (await _secure.read(key: keyName)) ?? ''; }
    catch (_) { return ''; }
  }
  static Future<void> save(String v) async {
    if (v.trim().isEmpty) { await _secure.delete(key: keyName); }
    else { await _secure.write(key: keyName, value: v.trim()); }
  }
}
