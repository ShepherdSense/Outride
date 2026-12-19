import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../models/tracking.dart';
import '../services/ble_scan.dart';
import '../services/fetch_map_marker.dart';
import '../services/gps_positioning.dart';
import '../services/operator_pose.dart';
import '../services/geo_projection.dart';
import '../services/tracker.dart';
import '../services/wifi_sense.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../utils/field_map_transform.dart';
import '../utils/hull.dart';
import 'airframe_overlay.dart';
import 'sensor_overlay.dart';
import '../services/maplibre_offline.dart';
import '../widgets/maplibre_basemap.dart';

/// Tracking tab in the RuView observatory style: dark field map with
/// glowing nodes, fused track readout as technical rows, node heights.
///
/// Honest by construction: altitude shows "unknown" when nodes are
/// coplanar, heading/speed appear only once the target moves between
/// fixes, and the type guess is always labeled low-confidence.
/// UI label for the fused RTI disturbance image (rti_imaging_weights).
/// Honesty contract: "estimated disturbance location (ground
/// projection)" — probability mass over the ground plane, never a
/// located object, never an identified target, never confirmed.
const String rtiImageLabel =
    'ESTIMATED DISTURBANCE LOCATION (GROUND PROJECTION)';

/// Fetch ball markers for the maps: primary ball purple, other
/// balls heard over the Meshtastic mesh green. Empty when no ball
/// has an honest position (no fix / no origin / report too old).
/// Distance/bearing reference is the live operator fix when one
/// exists, else the defended point — never the simulated anchor.
List<FetchMapMarker> fetchMarkersForState(AppState state) {
  final driver = state.fetchDriver;
  if (driver == null) return const [];
  final live = state.liveOperatorFix;
  final out = <FetchMapMarker>[];
  for (final id in driver.ballIds) {
    final m = buildFetchMapMarker(
      gps: driver.gpsByBall[id],
      origin: state.gpsOrigin, // real origin only, never sim anchor
      reference:
          live != null ? (lat: live.lat, lon: live.lon) : state.defendedLatLon,
      referenceLabel: live != null ? 'YOU' : 'DEFENDED',
      untrusted: driver.gpsByBall[id]?.untrusted ?? false,
      primary: id == driver.primaryBallId,
    );
    if (m != null) out.add(m);
  }
  out.sort((a, b) => (b.primary ? 1 : 0) - (a.primary ? 1 : 0));
  return out;
}

/// First/primary marker, for status and fit extent.
FetchMapMarker? fetchMarkerForState(AppState state) {
  final ms = fetchMarkersForState(state);
  return ms.isEmpty ? null : ms.first;
}

/// Meshtastic mesh links to draw: real edges only — latest live
/// Meshtastic link samples between placed nodes, plus Fetch balls'
/// reported mesh neighbors. Never invented pairs.
List<MeshMapLink> meshLinksForState(
    AppState state, List<FetchMapMarker> markers) {
  if (state.settings.simulatedMode) return const [];
  final nodes = state.effectiveNodes;
  final seen = <String>{};
  final out = <MeshMapLink>[];
  void add(String a, String b, double x1, double y1, double x2, double y2,
      String? label) {
    final key = ([a, b]..sort()).join('|');
    if (!seen.add(key)) return;
    out.add(MeshMapLink(x1, y1, x2, y2, label: label));
  }

  final now = DateTime.now();
  for (final samples in state.history.values) {
    if (samples.isEmpty) continue;
    final last = samples.last;
    if (!last.fromNode.startsWith('meshtastic:') ||
        !last.toNode.startsWith('meshtastic:')) {
      continue;
    }
    if (now.difference(last.timestamp) > const Duration(minutes: 15)) {
      continue;
    }
    final a = nodes[last.fromNode], b = nodes[last.toNode];
    if (a == null || b == null) continue;
    add(last.fromNode, last.toNode, a.x, a.y, b.x, b.y,
        last.snr != null ? 'SNR ${last.snr!.toStringAsFixed(0)}' : null);
  }
  // Fetch-reported mesh neighbors: ball -> ball / meshtastic node.
  final driver = state.fetchDriver;
  if (driver != null) {
    final byId = {for (final m in markers) m.ballId: m};
    for (final m in markers) {
      final links = driver.gpsByBall[m.ballId]?.meshLinks ?? const <String>[];
      for (final n in links) {
        final other = byId[n];
        if (other != null) {
          add('fetch:${m.ballId}', 'fetch:$n', m.x, m.y, other.x, other.y,
              m.untrusted ? 'MESH (CLAIMED)' : null);
          continue;
        }
        final node = nodes[n] ?? nodes['meshtastic:$n'];
        if (node != null) {
          add('fetch:${m.ballId}', node.nodeId, m.x, m.y, node.x, node.y,
              m.untrusted ? 'MESH (CLAIMED)' : null);
        }
      }
    }
  }
  return out;
}

/// Map status text for Fetch (marker label, or why there is none).
String? fetchStatusForState(AppState state) {
  final driver = state.fetchDriver;
  if (driver == null) return null;
  final markers = fetchMarkersForState(state);
  if (markers.isNotEmpty) {
    final meshed = markers.where((m) => m.meshed && !m.primary).length;
    return '${markers.first.label}'
        '${markers.length > 1 ? ' · +${markers.length - 1} FETCH${meshed > 0 ? ' ($meshed MESHED)' : ''}' : ''}';
  }
  return fetchMapStatus(
    hasDriver: true,
    gps: driver.latestGps,
    origin: state.gpsOrigin,
    marker: null,
  );
}

class TrackingScreen extends StatefulWidget {
  const TrackingScreen({super.key, required this.state});

  final AppState state;

  @override
  State<TrackingScreen> createState() => _TrackingScreenState();
}

class _TrackingScreenState extends State<TrackingScreen> {
  /// nodeId being dragged, 'defended', or null.
  String? _dragging;

  /// Transform captured at pan start, used for the whole drag.
  /// Follow mode re-centers the map on the operator, so the
  /// visible transform changes when follow turns off mid-grab;
  /// mapping pan updates through the pan-start transform keeps
  /// the grabbed node under the finger instead of teleporting it
  /// by the operator's distance from the field centroid.
  FieldMapTransform? _dragTransform;

  /// Shadow (attenuation) heatmap overlay on the field map.
  bool _showShadow = true;

  /// Fused RTI disturbance image overlay (rtiImageLabel).
  bool _showRti = true;

  // Heat-layer smoothers (v0.30.1): owned by the screen state, not
  // the painter — the painter object is rebuilt every frame, so
  // per-cell easing state has to live here to survive repaints.
  final _shadowSmoother = HeatSmoother();
  final _rtiSmoother = HeatSmoother();

  /// Node health overlay: recolor node dots by link freshness
  /// (green/amber/red/grey) instead of driver color.
  bool _showHealth = false;

  /// Universal sensor observation overlay (lidar arcs, acoustic
  /// bearings, camera motion…). Needs a GPS origin to project.
  bool _showSensors = true;

  /// Cooperative-contacts layer: CoT friendly platforms (air AND
  /// ground), Remote ID contacts, operator points. Renamed from
  /// AIR in v0.23.0 — the layer stopped being air-only when
  /// PRC-163 ground PLI joined it; the toggle copy now says what
  /// it gates.
  bool _showContacts = true;

  /// Wi-Fi tripwire layer (v0.30.1): the APs this device sees,
  /// with the associated (handshook) AP and any tripped AP marked.
  /// Off by default — "enable" is opt-in. APs have no field
  /// position, so the layer is a panel under the map, not dots
  /// on it.
  bool _showWifiTripwires = false;

  /// Bluetooth tripwire layer (v0.30.1): BLE advertisers from
  /// passive scan, with RSSI proximity (est.). Same deal: panel,
  /// not dots — an advertiser's position is unknown.
  bool _showBleTripwires = false;

  /// Map zoom (wheel / buttons). Pinch is reserved for node dragging.
  double _mapZoom = 1.0;

  /// Fullscreen field map: the map fills the whole tab area.
  bool _mapFullscreen = false;

  /// What the tile-pack layer is currently rendering (pack name +
  /// zoom), for the status line under the map. Null = no tiles.
  /// Starts as web on web so the first frame never claims tiles
  /// are unavailable there — the loader is the tile source, even
  /// before its first tile lands.

  /// Compact layer-toggle buttons for the field-map header: tight
  /// padding so all four fit across a phone-width card when wrapped.
  static final _toggleStyle = TextButton.styleFrom(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    minimumSize: const Size(0, 32),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  /// The field points the map fits: every node + the defended
  /// point + the live track, if any. Shared by the transform
  /// builder and the zoom math so both fit the same extent.
  List<math.Point<double>> _fieldPoints(List<NodePosition> nodes) {
    final pts = <math.Point<double>>[
      for (final n in nodes) math.Point(n.x, n.y),
      math.Point(state.defended.x, state.defended.y),
    ];
    final t = state.track;
    if (t != null) pts.add(math.Point(t.x, t.y));
    // A Fetch ball 2-3 km out (search & rescue) belongs in the
    // fit extent; at 1:1 tile scale the painter edge-clamps it
    // with its distance/bearing instead of losing it offscreen.
    for (final fetch in fetchMarkersForState(state)) {
      // SAR fit cap: a far/spoofed ball must not zoom the field
      // away; beyond 5 km it edge-clamps with distance/bearing.
      final dx = fetch.x - state.defended.x;
      final dy = fetch.y - state.defended.y;
      if (dx * dx + dy * dy <= 5000 * 5000) {
        pts.add(math.Point(fetch.x, fetch.y));
      }
    }
    return pts;
  }

  /// The tile-native view scale (screen px per meter) for [pts] at
  /// [size] when 1:1 is on, else null — preference off, or no
  /// origin (no tiles to be 1:1 with). The transform builder, the
  /// zoom buttons, and the 1:1 button label all read this, so they
  /// agree on whether 1:1 is actually in effect.
  double? _oneToOneScale(Size size, List<math.Point<double>> pts) {
    if (!state.tileOneToOne) return null;
    final origin = state.displayOrigin;
    if (origin == null) return null;
    final fit = FieldMapTransform.fit(size, pts, zoom: 1.0);
    // No _tileStatus.zoom here (Dec 18 blink): status zoom ->
    // 1:1 scale -> view bounds -> pack choice -> status zoom
    // oscillated between packs/zooms, strobing the map.
    final tileZoom = bestZoomForView(
      viewMetersPerPixel: 1 / fit.scale,
      latitude: origin.lat,
      minZoom: 0,
      maxZoom: 16,
    );
    // A low-zoom pack (e.g. SEARCH AREA z6) at 1:1 shows a
    // ~3,000 km range and paints a solid grid — field maps need
    // z>=12 for 1:1 to mean anything. Below that, fit view.
    if (tileZoom < 12) return null;
    return tileNativeScalePxPerMeter(tileZoom, origin.lat);
  }

  /// The map-zoom multiplier that puts the view at the tile-native
  /// 1:1 scale for [pts] at [size], or null when there is no origin.
  /// A manual zoom while 1:1 is on starts from this multiplier —
  /// not the stale fit zoom — so the view doesn't jump when 1:1
  /// turns off.
  double? _oneToOneZoom(Size size, List<math.Point<double>> pts) {
    final origin = state.displayOrigin;
    if (origin == null) return null;
    final fit = FieldMapTransform.fit(size, pts, zoom: 1.0);
    // No _tileStatus.zoom here (Dec 18 blink): status zoom ->
    // 1:1 scale -> view bounds -> pack choice -> status zoom
    // oscillated between packs/zooms, strobing the map.
    final tileZoom = bestZoomForView(
      viewMetersPerPixel: 1 / fit.scale,
      latitude: origin.lat,
      minZoom: 0,
      maxZoom: 16,
    );
    if (tileZoom < 12) return null;
    return mapZoomForTileOneToOne(
      fitScalePxPerMeter: fit.scale,
      tileZoom: tileZoom,
      latitude: origin.lat,
    ).clamp(0.001, 8.0);
  }

  /// The 1:1 button's label for the transform in use (v0.29.5):
  /// '1:1 ON' only when the map is actually rendering at the
  /// tile-native scale, the stretch ('×N') when fitted/stretched,
  /// 'FIT' when there is no origin (no tiles to scale). Computed
  /// from the transform in use, so it can never say '1:1' while
  /// stretched the way the v0.29.4 button did (its label never
  /// changed at all).
  String _scaleLabelText({required bool oneToOneActive, required double renderScale}) =>
      oneToOneActive ? '1:1 ON' : '×${renderScale.toStringAsFixed(1)}';

  String _oneToOneButtonLabel(FieldMapTransform tr, bool oneToOneActive) {
    if (oneToOneActive) return '1:1 ON';
    final origin = state.displayOrigin;
    if (origin == null) return 'FIT';
    // No _tileStatus.zoom here (Dec 18 blink): status zoom ->
    // 1:1 scale -> view bounds -> pack choice -> status zoom
    // oscillated between packs/zooms, strobing the map.
    final tileZoom = bestZoomForView(
      viewMetersPerPixel: 1 / tr.scale,
      latitude: origin.lat,
      minZoom: 0,
      maxZoom: 16,
    );
    return _scaleLabelText(
      oneToOneActive: false, renderScale: tr.scale / tileNativeScalePxPerMeter(tileZoom, origin.lat),
    );
  }

  void _bumpMapZoom(double f, Size size, List<NodePosition> nodes) =>
      setState(() {
        // Wide clamp (v0.29.4): the 1:1 tile scale sits near
        // _mapZoom 0.04 — the old 0.5 floor would have snapped a
        // 1:1 view back to 0.5 on the next wheel tick or +/− tap.
        // Floor 0.001, not 0.01: on a wide (2560px) window the
        // fit scale can reach 60 px/m, so 1:1 needs zoom 0.0085 —
        // a 0.01 floor would clamp it to x1.2 and break the
        // button's promise. The layer's 100-tile cap bounds the
        // zoomed-out case, so the lower floor is safe.
        // Leaving 1:1 (v0.29.5): a manual zoom means the operator
        // wants a different scale, so the shared 1:1 preference
        // turns off — and the bump starts from the 1:1 multiplier,
        // not the stale fit zoom, so the view doesn't jump. Only
        // when 1:1 was actually in effect: with no origin there is
        // no 1:1 multiplier, and seeding from 1.0 would discard
        // the operator's manual zoom and jump the view (live mode
        // before any GPS origin is set). With no multiplier the
        // preference stays on — the map takes 1:1 when an origin
        // appears — and the bump starts from the zoom the operator
        // already had.
        if (state.tileOneToOne) {
          final oneToOneZoom = _oneToOneZoom(size, _fieldPoints(nodes));
          if (oneToOneZoom != null) {
            _mapZoom = oneToOneZoom;
            state.setTileOneToOne(false);
          }
        }
        _mapZoom = (_mapZoom * f).clamp(0.001, 8.0);
      });

  AppState get state => widget.state;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final nodes = state.effectiveNodes.values.toList();
        final live = !state.settings.simulatedMode;
        if (_mapFullscreen) {
          return Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: _mapVisualization(nodes, live, expand: true),
                ),
              ),
              Positioned(
                top: 12,
                left: 12,
                child: _fullscreenChip(),
              ),
            ],
          );
        }
        return ListView(
          padding: const EdgeInsets.all(12),
          children: [
            _mapCard(nodes, live),
            const SizedBox(height: 12),
            if (live) ...[
              _gpsCard(nodes),
              const SizedBox(height: 12),
            ],
            _readoutCard(),
            const SizedBox(height: 12),
            if (state.airframeRecords.isNotEmpty ||
                state.groundTrackRecords.isNotEmpty ||
                state.ridContacts.isNotEmpty ||
                state.settings.remoteIdEnabled) ...[
              _airContactsCard(),
              const SizedBox(height: 12),
            ],
            if (live) ...[
              _nodeHeightsCard(nodes),
              const SizedBox(height: 12),
            ],
            const _TrackScopeNote(),
          ],
        );
      },
    );
  }

  Widget _mapCard(List<NodePosition> nodes, bool live) {
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header: title + mode label + fullscreen on the first row;
          // the four layer toggles get their own wrapping row below.
          // They used to share the title row, which overflowed the
          // card on phone widths — HEALTH clipped mid-word and
          // SENSORS fell off the screen entirely (field report
          // 2026-10-20).
          Row(
            children: [
              Text('FIELD MAP', style: OutrideType.section()),
              const Spacer(),
              IconButton(
                tooltip: 'FULLSCREEN',
                icon: const Icon(Icons.fullscreen,
                    color: OutrideColors.muted, size: 20),
                onPressed: () => setState(() => _mapFullscreen = true),
              ),
            ],
          ),
          Wrap(
            spacing: 4,
            runSpacing: 0,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                style: _toggleStyle,
                onPressed: () => setState(() => _showShadow = !_showShadow),
                child: Text(_showShadow ? 'SHADOW ON' : 'SHADOW OFF'),
              ),
              TextButton(
                style: _toggleStyle,
                onPressed: () => setState(() => _showRti = !_showRti),
                child: Text(_showRti ? 'RTI ON' : 'RTI OFF'),
              ),
              TextButton(
                style: _toggleStyle,
                onPressed: () => setState(() => _showHealth = !_showHealth),
                child: Text(_showHealth ? 'HEALTH ON' : 'HEALTH OFF'),
              ),
              TextButton(
                style: _toggleStyle,
                onPressed: () => setState(() => _showSensors = !_showSensors),
                child: Text(_showSensors ? 'SENSORS ON' : 'SENSORS OFF'),
              ),
              TextButton(
                style: _toggleStyle,
                onPressed: () => setState(() => _showContacts = !_showContacts),
                child: Text(_showContacts ? 'CONTACTS ON' : 'CONTACTS OFF'),
              ),
              // Tripwire layers (v0.30.1): the map shows what
              // tripwires are available — Wi-Fi APs (handshook +
              // tripped) and BLE advertisers. Exact labels per
              // Jeremy; state shows by colour + weight, never by
              // changing the words.
              TextButton(
                style: _toggleStyle,
                onPressed: () =>
                    setState(() => _showWifiTripwires = !_showWifiTripwires),
                child: Text('Wi-Fi tripwires',
                    style: TextStyle(
                        color: _showWifiTripwires
                            ? OutrideColors.purple
                            : OutrideColors.muted,
                        fontWeight: _showWifiTripwires
                            ? FontWeight.w800
                            : FontWeight.w400)),
              ),
              TextButton(
                style: _toggleStyle,
                onPressed: () =>
                    setState(() => _showBleTripwires = !_showBleTripwires),
                child: Text('BLE tripwires',
                    style: TextStyle(
                        color: _showBleTripwires
                            ? OutrideColors.purple
                            : OutrideColors.muted,
                        fontWeight: _showBleTripwires
                            ? FontWeight.w800
                            : FontWeight.w400)),
              ),
              // Live GPS (v0.28.0, EXPERIMENTAL): continuous position
              // stream for the "you are here" marker. Denied or
              // unavailable falls back to the simulated operator
              // position — the map still works.
              TextButton(
                style: _toggleStyle,
                onPressed: () {
                  if (state.liveGpsState == LiveGpsState.off ||
                      state.liveGpsState == LiveGpsState.denied ||
                      state.liveGpsState == LiveGpsState.unavailable) {
                    unawaited(state.startLiveGps());
                  } else {
                    unawaited(state.stopLiveGps());
                  }
                },
                child: Text(switch (state.liveGpsState) {
                  LiveGpsState.off => 'LIVE GPS OFF',
                  LiveGpsState.starting => 'LIVE GPS…',
                  LiveGpsState.live => state.liveOperatorFix != null
                      ? 'LIVE GPS ON'
                      : 'LIVE GPS — NO FIX YET',
                  LiveGpsState.denied => 'LIVE GPS DENIED',
                  LiveGpsState.unavailable => 'LIVE GPS N/A',
                }),
              ),
              // Follow mode: keep the map centered on the operator.
              // Any map drag turns it off (the operator took over).
              TextButton(
                style: _toggleStyle,
                onPressed: state.mapOperatorPosition == null
                    ? null
                    : () => state.setLiveGpsFollow(!state.liveGpsFollow),
                child: Text(state.liveGpsFollow ? 'FOLLOW ON' : 'FOLLOW OFF'),
              ),
              // Mode label rides the toggle wrap: in the title row it
              // still overflowed narrow cards under fallback fonts.
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  live ? 'LIVE LAYOUT' : 'SIMULATED LAYOUT',
                  style: OutrideType.section(10).copyWith(
                    color: live ? OutrideColors.green : OutrideColors.orange,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'DRAG NODES TO THEIR REAL SPOTS. DRAG THE RED MARKER TO MOVE THE DEFENDED POINT. '
            'THE SHADOW IS WHERE THE RF FIELD DIMS — WHAT THE WAVES ARE HITTING. '
            'SCROLL OR USE +/− TO ZOOM. ONE MAP, EVERY RADIO: NODE COLORS MARK THE DRIVER.',
            style: OutrideType.section(10),
          ),
          const SizedBox(height: 6),
          Text(
            'FUSED IMAGE: $rtiImageLabel — PROBABILITY MASS OVER THE GROUND PLANE FROM THE '
            'DIRECTION-SPLIT, AREA-NORMALIZED RTI LAYER. AN ESTIMATE OF WHERE THE FIELD IS '
            'DISTURBED — NEVER A POSITION FIX, NEVER AN IDENTIFICATION.',
            style: OutrideType.section(10),
          ),
          const SizedBox(height: 8),
          if (_showHealth) _healthLegend() else _driverLegend(nodes),
          const SizedBox(height: 8),
          _mapVisualization(nodes, live),
          const SizedBox(height: 6),
          _mapStatusLine(),
          if (_showWifiTripwires) ...[
            const SizedBox(height: 8),
            _wifiTripwirePanel(),
          ],
          if (_showBleTripwires) ...[
            const SizedBox(height: 8),
            _bleTripwirePanel(),
          ],
          if (live) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: state.resetLayout,
                child: const Text('RESET LAYOUT'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Wi-Fi tripwire layer (v0.30.1): what Wi-Fi tripwires are
  /// available — the APs this device sees. HANDSHOOK marks the AP
  /// this device associated with (handshake complete); TRIPPED
  /// marks an AP whose RSSI is dipping. Listen-only: nothing here
  /// transmits, and APs have no map position, so they are listed,
  /// never plotted.
  Widget _wifiTripwirePanel() {
    final wifi = state.wifi;
    final readings = wifi.readings;
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('WI-FI TRIPWIRES',
                    style: OutrideType.section(),
                    overflow: TextOverflow.ellipsis),
              ),
              Text('${readings.length} AP${readings.length == 1 ? '' : 'S'}',
                  style: OutrideType.section(10)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'EACH AP IS A TRIPWIRE: A SUSTAINED RSSI DIP ON ITS PATH IS A DISTURBANCE. '
            'HANDSHOOK = ASSOCIATED WITH THIS DEVICE. NO MAP POSITION — RSSI ONLY.',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          const SizedBox(height: 8),
          if (!wifi.running) ...[
            Text('WI-FI VISION IS OFF — NOTHING IS BEING SENSED.',
                style: OutrideType.section(10)
                    .copyWith(color: OutrideColors.amber)),
            const SizedBox(height: 6),
            TextButton(
              onPressed: () => state.toggleWifiVision(true),
              child: const Text('START WI-FI VISION'),
            ),
          ] else if (readings.isEmpty) ...[
            Text('SCANNING — NO APS SEEN YET.', style: OutrideType.section(10)),
          ] else
            for (final r in readings)
              _wifiApRow(
                  r,
                  wifi.disturbedBssids.contains(r.bssid) ||
                      wifi.activeCrossings.containsKey(r.bssid)),
        ],
      ),
    );
  }

  Widget _wifiApRow(WifiApReading r, bool tripped) {
    final shortBssid =
        r.bssid.length > 5 ? r.bssid.substring(r.bssid.length - 5) : r.bssid;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.wifi, color: OutrideColors.blue, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${r.ssid.isEmpty ? '(HIDDEN SSID)' : r.ssid}  ·  $shortBssid',
                  style: OutrideType.rowValue(OutrideColors.onDark)
                      .copyWith(fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text('${r.rssiDbm.toStringAsFixed(0)} dBm',
                  style: OutrideType.rowLabel()),
            ],
          ),
          // Tags ride their own wrapping line: a connected AP can
          // also trip, and HANDSHOOK + TRIPPED + RSSI do not fit
          // one phone-width row together.
          if (r.isConnected || tripped) ...[
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (r.isConnected)
                  const OutrideChip(
                      label: 'HANDSHOOK', color: OutrideColors.green),
                if (tripped)
                  const OutrideChip(
                      label: 'TRIPPED', color: OutrideColors.amber),
              ],
            ),
          ],
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: ((r.rssiDbm + 100) / 70).clamp(0.0, 1.0),
              minHeight: 4,
              backgroundColor: OutrideColors.surface2,
              valueColor: AlwaysStoppedAnimation<Color>(
                tripped ? OutrideColors.amber : OutrideColors.blue,
              ),
            ),
          ),
          const SizedBox(height: 3),
          Text(
            '~${r.estimatedDistanceM.toStringAsFixed(0)} M (EST.)',
            style: OutrideType.section(10).copyWith(color: OutrideColors.muted),
          ),
        ],
      ),
    );
  }

  /// Bluetooth tripwire layer (v0.30.1): BLE advertisers from
  /// passive scan — phones, earbuds, beacons, wearables that
  /// broadcast. Never connects to anything; position unknown,
  /// proximity from RSSI (est.). Listed under the map, never
  /// plotted.
  Widget _bleTripwirePanel() {
    final ble = state.wifi.ble;
    final devices = ble.devices;
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('BLUETOOTH TRIPWIRES',
                    style: OutrideType.section(),
                    overflow: TextOverflow.ellipsis),
              ),
              Text('${devices.length} DEVICE${devices.length == 1 ? '' : 'S'}',
                  style: OutrideType.section(10)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'PASSIVE SCAN — PHONES, EARBUDS, BEACONS AND WEARABLES THAT BROADCAST, '
            'ROUGHLY 10–30 M. NEVER CONNECTS TO ANYTHING. POSITION UNKNOWN — '
            'PROXIMITY FROM RSSI (EST.).',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: ble.scanning
                ? null
                : () async {
                    await ble.scan(simulate: state.settings.simulatedMode);
                    if (mounted) setState(() {});
                  },
            child: Text(ble.scanning ? 'SCANNING…' : 'SCAN FOR BLE'),
          ),
          const SizedBox(height: 6),
          if (ble.scanning)
            Text('SCANNING…',
                style:
                    OutrideType.section(10).copyWith(color: OutrideColors.blue))
          else if (ble.error != null)
            Text(ble.error!,
                style:
                    OutrideType.section(10).copyWith(color: OutrideColors.red))
          else if (devices.isEmpty)
            Text('NO BLE DEVICES SEEN YET — TAP SCAN.',
                style: OutrideType.section(10))
          else
            for (final d in devices) _bleDeviceRow(d),
        ],
      ),
    );
  }

  Widget _bleDeviceRow(BleNearbyDevice d) {
    final shortId = d.id.length > 5 ? d.id.substring(d.id.length - 5) : d.id;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.bluetooth, color: OutrideColors.blue, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${d.name}  ·  $shortId',
                  style: OutrideType.rowValue(OutrideColors.onDark)
                      .copyWith(fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text('${d.rssiDbm.toStringAsFixed(0)} dBm',
                  style: OutrideType.rowLabel()),
            ],
          ),
          const SizedBox(height: 4),
          // Bucket word on its own line: icon + chip + RSSI do not
          // fit one phone-width row (overflowed 7.6 px at 360 px).
          Row(
            children: [
              OutrideChip(
                  label: d.proximityLabel.replaceAll(' (est.)', ''),
                  color: OutrideColors.blue),
            ],
          ),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: ((d.rssiDbm + 100) / 70).clamp(0.0, 1.0),
              minHeight: 4,
              backgroundColor: OutrideColors.surface2,
              valueColor:
                  const AlwaysStoppedAnimation<Color>(OutrideColors.blue),
            ),
          ),
          const SizedBox(height: 3),
          Text(
            'SEEN ${_ageLabel(d.lastSeen)} AGO',
            style: OutrideType.section(10).copyWith(color: OutrideColors.muted),
          ),
        ],
      ),
    );
  }

  String _ageLabel(DateTime t) {
    // Clamp at 0: a device whose lastSeen is in the future (clock
    // skew) must never read as a negative age.
    final s = math.max(0, DateTime.now().difference(t).inSeconds);
    if (s < 60) return '${s}S';
    final m = s ~/ 60;
    if (m < 60) return '${m}M';
    return '${m ~/ 60}H';
  }

  /// The interactive field map visualization. With [expand], it fills
  /// whatever space the parent gives it (fullscreen mode); otherwise
  /// it renders at the standard card height.
  Widget _mapVisualization(List<NodePosition> nodes, bool live,
      {bool expand = false}) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final h = expand ? constraints.maxHeight : 320.0;
        final size = Size(constraints.maxWidth, h.isFinite ? h : 320.0);
        final tr = _buildTransform(size, nodes);
        // Whether the map is actually rendering at 1:1 (v0.29.5):
        // shared by the 1:1 button's label and highlight.
        final oneToOneActive =
            _oneToOneScale(size, _fieldPoints(nodes)) != null;
        final origin = state.gpsOrigin;
        return SizedBox.fromSize(
          size: size,
          child: Stack(
          children: [
            // Offline tile packs (v0.28.0, EXPERIMENTAL): pack tiles
            // under the field overlay. No origin or no packs means
            // no layer — the field canvas is exactly as before. On
            // web the packs are unavailable by design and the layer
            // fetches USGS tiles live through the web loader instead
            // (v0.29.3) — same cap, same grid fallback.
            Positioned.fill(
              child: MapLibreBasemap(
                size: size,
                transform: tr,
                originLat: state.displayOrigin?.lat,
                originLon: state.displayOrigin?.lon,
                gpsLat: state.liveOperatorFix?.lat,
                gpsLon: state.liveOperatorFix?.lon,
                gpsAccuracyM: state.mapOperatorAccuracyM,
                conus: state.liveOperatorFix == null && !state.mapOperatorIsLive && state.gpsOrigin == null,
              ),
            ),
            if (!(state.liveOperatorFix == null && !state.mapOperatorIsLive && state.gpsOrigin == null))
            Listener(
              onPointerSignal: (signal) {
                if (signal is PointerScrollEvent) {
                  _bumpMapZoom(
                      signal.scrollDelta.dy < 0 ? 1.12 : 1 / 1.12, size, nodes);
                }
              },
              child: GestureDetector(
                onPanStart: (d) =>
                    _onPanStart(d.localPosition, size, nodes, live),
                onPanUpdate: (d) => _onPanUpdate(d.localPosition, size, live),
                onPanEnd: (_) => setState(() {
                  _dragging = null;
                  _dragTransform = null;
                }),
                child: RepaintBoundary(
                  child: CustomPaint(
                  size: size,
                  painter: TrackingMapPainter(
                    transform: tr,
                    nodes: nodes,
                    disturbedPairs: state.disturbedPairs,
                    defended: state.defended,
                    track: state.track,
                    shadow: state.shadow,
                    showShadow: _showShadow,
                    shadowSmoother: _shadowSmoother,
                    rti: state.rtiImage,
                    showRti: _showRti,
                    rtiSmoother: _rtiSmoother,
                    showHealth: _showHealth,
                    nodeHealth: _showHealth ? state.nodeHealthMap : const {},
                    operatorPos: state.mapOperatorMeters,
                    operatorAccuracyM: state.mapOperatorAccuracyM,
                    operatorLive: state.mapOperatorIsLive,
                    fetchMarkers: fetchMarkersForState(state),
                    meshLinks:
                        meshLinksForState(state, fetchMarkersForState(state)),
                  ),
                  ),
                ),
              ),
            ),
            // Universal sensor observations (lidar arcs, acoustic
            // bearings, camera motion…). Above tracks reads best.
            // Needs a GPS origin to project lat/lon → map.
            if (_showSensors && origin != null)
              ...sensorObservationLayer(
                observations: state.sensorObservations,
                project: (lat, lon) {
                  final m = latLonToMeters(lat, lon, origin.lat, origin.lon);
                  return tr.toScreen(m.x, m.y);
                },
                metersToPx: tr.scale,
              ),
            // Airframes (Skydio P1/P2): friendly platforms, Remote ID
            // contacts, operator points. Diamonds = aircraft,
            // squares = operator/takeoff. Needs the GPS origin.
            if (_showContacts && origin != null)
              ...airframeLayer(
                records: state.airframeRecords,
                ridContacts: state.ridContacts,
                project: (lat, lon) {
                  final m = latLonToMeters(lat, lon, origin.lat, origin.lon);
                  return tr.toScreen(m.x, m.y);
                },
              ),
            // Friendly ground tracks (PRC-163 PLI, v0.23.0): person
            // glyphs — never diamonds — under the same CONTACTS
            // toggle. Projection uses the display origin (the GPS
            // origin, or the sim demo anchor in simulated mode).
            if (_showContacts && state.displayOrigin != null)
              ...groundLayer(
                records: state.groundTrackRecords,
                project: (lat, lon) {
                  final o = state.displayOrigin!;
                  final m = latLonToMeters(lat, lon, o.lat, o.lon);
                  return tr.toScreen(m.x, m.y);
                },
              ),
            Positioned(
              right: 4,
              top: 4,
              child: OutrideZoomControls(
                onZoomIn: () => _bumpMapZoom(1.25, size, nodes),
                onZoomOut: () => _bumpMapZoom(1 / 1.25, size, nodes),
                // 1:1 (v0.29.5): a shared preference with the
                // compact map, default ON. Tapping toggles it; the
                // button's label and highlight show the true state
                // — '1:1 ON' only while the map is actually at the
                // tile-native scale, the stretch ('×N') when
                // fitted. Toggling off returns to the manual zoom
                // (fit if the operator never zoomed).
                onReset: () => state.setTileOneToOne(!state.tileOneToOne),
                resetLabel: _oneToOneButtonLabel(tr, oneToOneActive),
                resetActive: oneToOneActive,
              ),
            ),
            // Compass rose: the map is north-up (world +y = north renders
            // toward the top), so this is a fixed orientation reference.
            const Positioned(
              left: 8,
              top: 8,
              child: _CompassRose(),
            ),
          ],
          ),
        );
      },
    );
  }

  FieldMapTransform _buildTransform(Size size, List<NodePosition> nodes) {
    final pts = _fieldPoints(nodes);
    final fit = FieldMapTransform.fit(size, pts, zoom: _mapZoom);
    // 1:1 (v0.29.5): the tile-native scale is the DEFAULT and a
    // shared preference — same center as the fit view (or the
    // operator under follow), at the native scale, so tiles render
    // crisp. Null when the preference is off or there is no origin
    // (no tiles to be 1:1 with): the map stays on the fit view.
    final oneToOneScale = _oneToOneScale(size, pts);
    final op = state.liveGpsFollow ? state.mapOperatorMeters : null;
    if (oneToOneScale != null) {
      return FieldMapTransform.centered(
        size: size,
        centerX: op?.x ?? fit.toWorldX(size.width / 2),
        centerY: op?.y ?? fit.toWorldY(size.height / 2),
        scale: oneToOneScale,
      );
    }
    // Follow mode (v0.28.0 live GPS): keep the map centered on the
    // operator at the same zoom — only the center moves.
    if (op != null) {
      return FieldMapTransform.centered(
        size: size,
        centerX: op.x,
        centerY: op.y,
        scale: fit.scale,
      );
    }
    return fit;
  }

  void _onPanStart(Offset p, Size size, List<NodePosition> nodes, bool live) {
    final tr = _buildTransform(size, nodes);
    // Defended point first (topmost).
    final d = tr.toScreen(state.defended.x, state.defended.y);
    if ((p - d).distance < 26) {
      // A real drag takes over from follow mode (hit-tested against
      // the visible, follow-centered transform first). The drag
      // then maps through the captured transform, so turning
      // follow off here cannot move the grabbed point.
      if (state.liveGpsFollow) state.setLiveGpsFollow(false);
      _dragTransform = tr;
      setState(() => _dragging = 'defended');
      return;
    }
    if (!live) return; // sim layout is fixed
    for (final n in nodes) {
      final s = tr.toScreen(n.x, n.y);
      if ((p - s).distance < 26) {
        if (state.liveGpsFollow) state.setLiveGpsFollow(false);
        _dragTransform = tr;
        setState(() => _dragging = n.nodeId);
        return;
      }
    }
  }

  void _onPanUpdate(Offset p, Size size, bool live) {
    final drag = _dragging;
    if (drag == null) return;
    // The pan-start transform, frozen for the drag — never the
    // live rebuild, which would jump when follow mode turns off.
    final tr = _dragTransform ??
        _buildTransform(size, state.effectiveNodes.values.toList());
    final wx = tr.toWorldX(p.dx);
    final wy = tr.toWorldY(p.dy);
    if (drag == 'defended') {
      state.moveDefended(wx, wy);
    } else if (live) {
      state.moveNode(drag, wx, wy);
    }
  }

  /// One-line map status: where YOU are (live GPS / simulated /
  /// denied fallback) and what tiles are rendering. Honest about
  /// distance: when the operator is far from the defended point
  /// the line says so and points at FOLLOW.
  Widget _mapStatusLine() {
    final op = state.mapOperatorPosition;
    final String you;
    if (state.mapOperatorIsLive) {
      final acc = state.mapOperatorAccuracyM;
      final dist = state.mapOperatorDistanceToDefendedM;
      final distText = dist != null && dist > 100
          ? ' · ${dist >= 1000 ? '${(dist / 1000).toStringAsFixed(1)} KM' : '${dist.toStringAsFixed(0)} M'} FROM DEFENDED'
          : '';
      you =
          'YOU: LIVE GPS${acc != null ? ' ±${acc.toStringAsFixed(0)} M' : ''}$distText'
          '${state.liveGpsFollow ? ' · FOLLOWING' : ''}';
    } else if (state.liveGpsState == LiveGpsState.denied ||
        state.liveGpsState == LiveGpsState.unavailable) {
      // "SIMULATED FALLBACK" is only true when a fallback marker
      // is actually drawn (simulated mode's demo anchor). Live
      // mode with GPS denied and no fix draws no YOU marker, so
      // the line must say NO POSITION instead (v0.29.2 review).
      you = op != null
          ? 'YOU: GPS ${state.liveGpsState == LiveGpsState.denied ? 'DENIED' : 'UNAVAILABLE'} — SIMULATED FALLBACK'
          : 'YOU: NO POSITION — TAP LIVE GPS';
    } else if (op != null) {
      you = 'YOU: SIMULATED (DEMO ANCHOR)';
    } else {
      you = 'YOU: NO POSITION — TAP LIVE GPS';
    }
    // The render scale is what the +/− and scroll zoom actually
    // move: 1:1 at the tile-native scale, ×N stretched otherwise.
    // The Z readout is the TILE zoom — already at the USGS z16 cap
    // at field zoom, so the buttons correctly leave it alone
    // (v0.29.4: by design, not a dead control).
    final tiles = 'MAPLIBRE ${basemapKind.value == BasemapKind.satellite ? 'SAT' : 'TOPO'} · ${MapLibreOffline.instance.label}';
    final fetch = fetchStatusForState(state);
    return Text(
      '$you · $tiles${fetch != null ? ' · $fetch' : ''}',
      style: OutrideType.section(10),
    );
  }

  /// Legend: which driver color marks which radio family on the map.
  Widget _driverLegend(List<NodePosition> nodes) {
    final drivers = <String>{};
    for (final n in nodes) {
      drivers.add(driverOf(n.nodeId));
    }
    if (drivers.length < 2) return const SizedBox.shrink();
    return Wrap(
      spacing: 14,
      runSpacing: 4,
      children: [
        for (final d in drivers)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: driverColor(d),
                ),
              ),
              const SizedBox(width: 5),
              Text(d.isEmpty ? 'UNKNOWN' : d.toUpperCase(),
                  style: OutrideType.section(10)),
            ],
          ),
      ],
    );
  }

  /// Legend for the node-health overlay: dot color = link freshness.
  Widget _healthLegend() {
    const items = [
      (OutrideColors.green, 'ALL LINKS LIVE'),
      (OutrideColors.amber, 'SOME STALE'),
      (OutrideColors.red, 'ALL STALE'),
      (OutrideColors.muted, 'NO LINKS'),
    ];
    return Wrap(
      spacing: 14,
      runSpacing: 4,
      children: [
        for (final (c, label) in items)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: c,
                ),
              ),
              const SizedBox(width: 5),
              Text(label, style: OutrideType.section(10)),
            ],
          ),
      ],
    );
  }

  /// Floating exit-fullscreen chip shown over fullscreen views.
  Widget _fullscreenChip() {
    return Material(
      color: OutrideColors.surface2.withAlpha(220),
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => setState(() => _mapFullscreen = false),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.fullscreen_exit,
                  color: OutrideColors.onDark, size: 16),
              const SizedBox(width: 6),
              Text('EXIT FULLSCREEN',
                  style: OutrideType.section(10)
                      .copyWith(color: OutrideColors.onDark)),
            ],
          ),
        ),
      ),
    );
  }

  /// Contacts readout (Skydio P1/P2; ground tracks v0.23.0): what
  /// the cooperative feeds report — friendly air platforms,
  /// friendly ground units, and Remote ID broadcasts. Copy is the
  /// honesty contract: RID identity is a CLAIM, coverage is
  /// broadcast-only, and an empty card never means an empty sky
  /// (or an empty field).
  Widget _airContactsCard() {
    final records = state.airframeRecords;
    final ground = state.groundTrackRecords;
    final contacts = state.ridContacts;
    String ageText(DateTime? seen) {
      if (seen == null) return '—';
      final s = DateTime.now().difference(seen).inSeconds;
      return s < 2 ? 'NOW' : '${s}s AGO';
    }

    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('CONTACTS', style: OutrideType.section()),
          const SizedBox(height: 8),
          if (records.isEmpty && contacts.isEmpty && ground.isEmpty)
            Text(
              'NOTHING HEARD YET. FRIENDLY AIRCRAFT ARRIVE VIA THE '
              'CONTROLLER COT FEED AND FRIENDLY GROUND UNITS '
              '(PRC-163 PLI) VIA THE SAME TAK FEED; CIVIL DRONES VIA '
              'REMOTE ID BROADCAST WHEN THE RECEIVER IS ON '
              '(SETTINGS → DRONES).',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
          for (final r in records) ...[
            _row(
              r.displayName,
              '${r.affiliationLabel} · ${r.classLabel} · ${ageText(r.lastSeen)}',
              airframeAffiliationColor(r.affiliationLabel),
            ),
            const SizedBox(height: 4),
          ],
          for (final c in contacts)
            if (c.serial == null ||
                !records.any((r) =>
                    r.serial?.toUpperCase() == c.serial!.toUpperCase())) ...[
              _row(
                c.serial ?? 'RID · NO ID',
                'UNKNOWN · CLASS C · BROADCAST CONTACT (${c.sourceKind}) '
                '· ${ageText(c.lastSeen)}',
                OutrideColors.amber,
              ),
              const SizedBox(height: 4),
            ],
          if (ground.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text('GROUND TRACKS — FRIENDLY PLI VIA THE TAK FEED',
                style: OutrideType.section()),
            const SizedBox(height: 6),
            for (final g in ground) ...[
              _row(
                g.displayName,
                '${g.affiliationLabel} · GROUND'
                '${g.batteryPct != null ? ' · BATT ${g.batteryPct!.round()}%' : ''}'
                '${g.speedMps != null ? ' · ${g.speedMps!.toStringAsFixed(1)} M/S' : ''}'
                ' · ${ageText(g.lastSeen)}',
                airframeAffiliationColor(g.affiliationLabel),
              ),
              const SizedBox(height: 4),
            ],
            Text(
              'A PRC-163 APPEARS HERE AS A POSITION ONLY: THE RADIO '
              'REPORTS WHERE ITS CARRIER IS (PLI) OVER THE TAK FEED. '
              'IT IS NOT A SENSING NODE — NO LINK METRICS EXIST FOR '
              'IT, AND ITS SILENCE REMOVES NOTHING.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            const SizedBox(height: 4),
          ],
          const SizedBox(height: 4),
          Text(
            'REMOTE ID IS A BROADCAST CLAIM — UNAUTHENTICATED AND '
            'SPOOFABLE. A WHITELIST MATCH RENDERS "FRIENDLY (CLAIMED)" '
            'UNTIL A COOPERATIVE FEED CORROBORATES IT. BROADCAST-ONLY '
            'COVERAGE: MILITARY D-MODEL AIRCRAFT MAY TRANSMIT NO '
            'REMOTE ID AT ALL — NO CONTACT NEVER MEANS NO DRONE.',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _readoutCard() {
    final t = state.track;
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('TRACK ESTIMATE', style: OutrideType.section()),
              const Spacer(),
              if (t != null) _relationChip(t.relation),
            ],
          ),
          const SizedBox(height: 12),
          if (t == null)
            Text(
              state.disturbedLinks.isNotEmpty
                  ? 'DISTURBANCE DETECTED, BUT THERE IS NOT ENOUGH GEOMETRY TO '
                      'PLACE IT. LOCALIZING NEEDS 3+ NODES WITH POSITIONS '
                      '(SPECTRUM-BAND ALERTS NEVER LOCALIZE).'
                  : 'NO ACTIVE TARGET. DISTURB A LINK AND THE ESTIMATE APPEARS HERE.',
              style: OutrideType.rowLabel(),
            )
          else ...[
            _row('POSITION', t.positionLabel, OutrideColors.onDark),
            _row('ALTITUDE', '', OutrideColors.muted),
            _altitudeBody(t),
            _row(
                'SPEED',
                t.speedMps == null
                    ? '—'
                    : '${t.speedMps!.toStringAsFixed(1)} M/S EST',
                OutrideColors.blue),
            _row(
                'HEADING',
                t.headingDeg == null
                    ? '—  TARGET NOT MOVING YET'
                    : '${t.headingCompass} ${t.headingDeg!.toStringAsFixed(0)}° EST',
                OutrideColors.blue),
            _row('SIZE', '${t.sizeClass} EST', OutrideColors.onDark),
            _row('TYPE GUESS', '${t.typeGuess} — LOW CONFIDENCE',
                OutrideColors.muted),
            _row('LINKS USED', '${t.linksUsed}', OutrideColors.muted),
            if (state.trackConfidence != null)
              _row(
                'CONFIDENCE',
                '${(state.trackConfidence!.displayed * 100).toStringAsFixed(0)}% EST'
                    ' — RF ${(state.trackConfidence!.base * 100).toStringAsFixed(0)}%'
                    '${state.trackConfidence!.upgrade > 0.005 ? ' +${(state.trackConfidence!.upgrade * 100).toStringAsFixed(0)}% ${state.trackConfidence!.applied.length} SENSOR${state.trackConfidence!.applied.length == 1 ? '' : 'S'}' : ''}',
                OutrideColors.green,
              ),
            if (state.trackConsistency != null &&
                !state.trackConsistency!.consistent)
              _row(
                'TRACK STATE',
                'INCONSISTENT — ${state.trackConsistency!.reason ?? 'fix jumps exceed the motion model'}',
                OutrideColors.red,
              ),
            if (t.stitchLabel != null)
              _row(
                  'STITCH',
                  '${t.stitchLabel} — AI ${(t.stitchConfidence! * 100).toStringAsFixed(0)}% SAME MOVER EST',
                  OutrideColors.purple),
          ],
        ],
      ),
    );
  }

  Widget _altitudeBody(TrackEstimate t) {
    if (t.altitudeM == null) {
      return Padding(
        padding: const EdgeInsets.only(left: 116, bottom: 4),
        child: Text(
          'UNKNOWN — NODES ARE COPLANAR. PUT ONE RADIO ON A MAST, ROOF OR HILL TO UNLOCK ALTITUDE.',
          style: OutrideType.section(10).copyWith(height: 1.6),
        ),
      );
    }
    final conf = t.altitudeConfidence;
    final qual = conf < 0.4
        ? 'ROUGH'
        : conf < 0.7
            ? 'MODERATE'
            : 'GOOD';
    return Padding(
      padding: const EdgeInsets.only(left: 116, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '≈ ${t.altitudeM!.toStringAsFixed(1)} M ABOVE GROUND — EST, $qual',
            style: OutrideType.readout(16, OutrideColors.green),
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: 180,
            child: LinearProgressIndicator(
              value: conf,
              color: OutrideColors.green,
              backgroundColor: OutrideColors.surface2,
              minHeight: 3,
            ),
          ),
        ],
      ),
    );
  }

  Widget _relationChip(String relation) {
    final color = switch (relation) {
      'INBOUND' || 'OVERHEAD' => OutrideColors.red,
      'OUTBOUND' => OutrideColors.green,
      'TRANSITING' => OutrideColors.amber,
      _ => OutrideColors.muted,
    };
    final icon = switch (relation) {
      'INBOUND' => Icons.arrow_downward,
      'OUTBOUND' => Icons.arrow_upward,
      'OVERHEAD' => Icons.warning_amber_rounded,
      'TRANSITING' => Icons.swap_horiz,
      'HOLDING' => Icons.pause,
      _ => Icons.help_outline,
    };
    return OutrideChip(label: relation, color: color, icon: icon);
  }

  Widget _row(String label, String value, Color color) {
    if (value.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Text(label, style: OutrideType.rowLabel()),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
              width: 108, child: Text(label, style: OutrideType.rowLabel())),
          Expanded(child: Text(value, style: OutrideType.rowValue(color))),
        ],
      ),
    );
  }

  Future<void> _editCallsign(
      BuildContext context, AppState state, NodePosition n) async {
    final ctl = TextEditingController(text: n.callsign ?? '');
    String? error;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          backgroundColor: OutrideColors.surface2,
          title: Text('CALLSIGN — ${n.nodeId}',
              style: OutrideType.rowValue(OutrideColors.onDark)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  'SHOWN OVER THIS NODE ON THE MAP. A-Z 0-9 DASH, UP TO 16 CHARACTERS. EMPTY CLEARS IT.',
                  style: OutrideType.section(10)),
              const SizedBox(height: 10),
              TextField(
                controller: ctl,
                autofocus: true,
                textCapitalization: TextCapitalization.characters,
                maxLength: 16,
                style: OutrideType.rowValue(OutrideColors.onDark),
                decoration: InputDecoration(
                  hintText: 'e.g. RAPTOR-1',
                  errorText: error,
                  counterText: '',
                ),
                onChanged: (_) => setD(() => error = null),
              ),
              if (n.callsign != null && !n.callsignByUser)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                      'CURRENTLY FROM THE NODE\u2019S BEACON — TYPING YOUR OWN OVERRIDES IT.',
                      style: OutrideType.section(10)),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('CANCEL'),
            ),
            if (n.callsignByUser)
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(''),
                child: const Text('CLEAR'),
              ),
            ElevatedButton(
              onPressed: () {
                final clean = AppState.cleanCallsign(ctl.text);
                if (ctl.text.trim().isNotEmpty && clean == null) {
                  setD(() => error = 'A-Z 0-9, DASH, UP TO 16 CHARS');
                  return;
                }
                Navigator.of(ctx).pop(ctl.text);
              },
              child: const Text('SAVE'),
            ),
          ],
        ),
      ),
    );
    ctl.dispose();
    if (result != null && context.mounted) {
      final ok = state.setNodeCallsign(n.nodeId, result);
      if (!ok && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('INVALID CALLSIGN')),
        );
      }
    }
  }

  /// GPS-assisted positioning: walk to each node with the device and tap
  /// the target button — the node's map position is set from the GPS fix,
  /// in meters east/north of the stored origin. The first capture sets
  /// the origin. Fix accuracy is always reported; coarse desktop fixes
  /// are labeled as such, never silently trusted.
  Widget _gpsCard(List<NodePosition> nodes) {
    final origin = state.gpsOrigin;
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Title alone on its row: title + button shared a row and
          // overflowed phone-width cards (same class as the FIELD
          // MAP header). Both capture buttons live in one wrap below.
          Text('GPS POSITIONING', style: OutrideType.section()),
          const SizedBox(height: 6),
          Text(
            'WALK TO EACH NODE WITH THIS DEVICE AND TAP THE TARGET BUTTON ON ITS ROW — ITS MAP POSITION IS SET FROM THE GPS FIX. '
            'THE FIRST CAPTURE SETS THE ORIGIN. ON WINDOWS, ENABLE LOCATION IN SETTINGS → PRIVACY & SECURITY → LOCATION.',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Text('ORIGIN  ', style: OutrideType.rowLabel()),
              Expanded(
                child: Text(
                  origin?.label ?? 'NOT SET — FIRST CAPTURE SETS IT',
                  style: OutrideType.rowValue(origin == null
                      ? OutrideColors.muted
                      : OutrideColors.green),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 4,
            runSpacing: 0,
            children: [
              TextButton(
                style: _toggleStyle,
                onPressed: state.gpsBusy ? null : state.setGpsOriginHere,
                child: const Text('SET ORIGIN HERE'),
              ),
              TextButton(
                style: _toggleStyle,
                onPressed: state.gpsBusy ? null : state.captureDefendedGps,
                child: const Text('SET DEFENDED HERE'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          for (final n in nodes)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                children: [
                  SizedBox(
                    width: 88,
                    child: Text(n.callsign ?? shortNodeId(n.nodeId),
                        style: OutrideType.rowValue(OutrideColors.onDark)
                            .copyWith(fontSize: 12),
                        overflow: TextOverflow.ellipsis),
                  ),
                  Expanded(
                    child: Text(n.gpsLabel,
                        style: OutrideType.rowValue(OutrideColors.muted)
                            .copyWith(fontSize: 11),
                        overflow: TextOverflow.ellipsis),
                  ),
                  SizedBox(
                    width: 118,
                    child: Text(
                        '${n.x.toStringAsFixed(1)}, ${n.y.toStringAsFixed(1)} M',
                        style: OutrideType.rowLabel(),
                        textAlign: TextAlign.right),
                  ),
                  IconButton(
                    icon: const Icon(Icons.gps_fixed, size: 18),
                    color: OutrideColors.green,
                    tooltip: 'Capture GPS position for ${n.nodeId}',
                    onPressed: state.gpsBusy
                        ? null
                        : () => state.captureNodeGps(n.nodeId),
                  ),
                  IconButton(
                    icon: const Icon(Icons.badge, size: 18),
                    color: OutrideColors.purple,
                    tooltip: 'Set callsign for ${n.nodeId}',
                    onPressed: () => _editCallsign(context, state, n),
                  ),
                ],
              ),
            ),
          if (state.gpsBusy || state.gpsMessage != null) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                if (state.gpsBusy)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                if (state.gpsBusy) const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    state.gpsBusy
                        ? 'ACQUIRING GPS FIX…'
                        : (state.gpsMessage ?? ''),
                    style: OutrideType.section(10).copyWith(
                      height: 1.6,
                      color: state.gpsBusy
                          ? OutrideColors.blue
                          : OutrideColors.amber,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _nodeHeightsCard(List<NodePosition> nodes) {
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('NODE HEIGHTS + ANTENNAS', style: OutrideType.section()),
          const SizedBox(height: 6),
          Text(
            'HEIGHT ABOVE GROUND PER NODE. ALTITUDE NEEDS NODES AT DIFFERENT HEIGHTS — A MAST OR ROOFTOP NODE UNLOCKS IT. '
            'SET EACH NODE\'S ANTENNA TYPE FOR THE 3D BEAM VIEW (PANEL AIM AUTO-POINTS AT THE NEAREST NODE).',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          const SizedBox(height: 8),
          for (final n in nodes)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  SizedBox(
                    width: 96,
                    child: Text(n.callsign ?? shortNodeId(n.nodeId),
                        style: OutrideType.rowValue(OutrideColors.onDark)
                            .copyWith(fontSize: 12),
                        overflow: TextOverflow.ellipsis),
                  ),
                  SizedBox(
                    width: 92,
                    child: DropdownButton<String>(
                      value: n.antenna,
                      isDense: true,
                      underline: const SizedBox(),
                      dropdownColor: OutrideColors.surface2,
                      style: OutrideType.rowValue(OutrideColors.blue)
                          .copyWith(fontSize: 12),
                      items: const [
                        DropdownMenuItem(value: 'whip', child: Text('WHIP')),
                        DropdownMenuItem(value: 'panel', child: Text('PANEL')),
                      ],
                      onChanged: (v) {
                        if (v != null) state.setNodeAntenna(n.nodeId, v);
                      },
                    ),
                  ),
                  Expanded(
                    child: Slider(
                      value: n.height.clamp(0.0, 60.0),
                      min: 0,
                      max: 60,
                      divisions: 60,
                      label: '${n.height.toStringAsFixed(0)} m',
                      onChanged: (v) => state.setNodeHeight(n.nodeId, v),
                    ),
                  ),
                  SizedBox(
                    width: 52,
                    child: Text('${n.height.toStringAsFixed(0)} M',
                        style: OutrideType.rowLabel(),
                        textAlign: TextAlign.right),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _TrackScopeNote extends StatelessWidget {
  const _TrackScopeNote();

  @override
  Widget build(BuildContext context) {
    return OutridePanel(
      child: Text(
        'TRACKING HONESTY — ONE TARGET AT A TIME (TWO SIMULTANEOUS MOVERS BLEND INTO ONE ESTIMATE). '
        'POSITION COMES FROM A COARSE 3D TOMOGRAPHIC GRID SEARCH OVER THE DISTURBED LINKS — AN ESTIMATE, NOT A FIX. '
        'ALTITUDE IS THE WEAKEST AXIS AND STAYS "UNKNOWN" UNTIL NODES SIT AT DIFFERENT HEIGHTS. '
        'TYPE GUESSES ARE HEURISTICS, NEVER IDENTIFICATION.',
        style: OutrideType.section(10).copyWith(height: 1.7),
      ),
    );
  }
}

/// Per-cell intensity smoother for the heat layers (v0.30.1): a
/// detection that pops from 0 to full alpha in one frame reads as
/// blocky and jumpy. The smoother eases each cell's displayed value
/// toward its measured value (35% of the remaining gap per repaint)
/// and decays cells that drop out of the feed instead of deleting
/// them, so heat fades in AND out. State lives here — not in the
/// painter — because the painter object is rebuilt on every frame.
class HeatSmoother {
  final Map<String, _HeatCell> _cells = {};

  /// Last targets handed to [smooth], by cell key. A cell still
  /// easing toward its target (or a ghost fading out with no target
  /// at all) is unsettled — see [settling].
  final Map<String, double> _targets = {};

  /// True while any cell is still easing toward its target or a
  /// ghost is still fading out. The smoother only advances inside
  /// paint(), so a painter that skips repaints must consult this:
  /// as long as it is true the frame is still animating and the
  /// repaint must happen. Once false, the displayed heat matches
  /// the feed and the frame can be reused.
  bool get settling {
    for (final e in _cells.entries) {
      final target = _targets[e.key];
      if (target == null) {
        if (e.value.v >= 0.02) return true;
      } else if ((e.value.v - target).abs() > 0.02) {
        return true;
      }
    }
    return false;
  }

  /// Cells to draw this frame: live cells eased toward their target,
  /// plus ghosts of recently-gone cells fading out.
  List<({double x, double y, double v})> smooth(
      List<({double x, double y, double v})> live) {
    final seen = <String>{};
    _targets.clear();
    for (final c in live) {
      final key = _key(c.x, c.y);
      seen.add(key);
      _targets[key] = c.v;
      final prev = _cells[key]?.v ?? 0.0;
      _cells[key] = _HeatCell(c.x, c.y, prev + (c.v - prev) * 0.35);
    }
    // Ghosts: cells gone from the feed decay instead of vanishing.
    final gone = <String>[];
    for (final e in _cells.entries) {
      if (seen.contains(e.key)) continue;
      final v = e.value.v * 0.65;
      if (v < 0.02) {
        gone.add(e.key);
      } else {
        _cells[e.key] = _HeatCell(e.value.x, e.value.y, v);
      }
    }
    for (final k in gone) {
      _cells.remove(k);
    }
    return [
      for (final c in _cells.values) (x: c.x, y: c.y, v: c.v),
    ];
  }

  static String _key(double x, double y) =>
      // Floor on a 2 m grid: the tracker grid step is >= 2.5 m, so
      // two distinct cells can never share a key, while a cell
      // jittering by centimetres cannot split across a key boundary
      // the way 0.1 m rounding could.
      '${(x / 2).floor()},${(y / 2).floor()}';
}

class _HeatCell {
  const _HeatCell(this.x, this.y, this.v);
  final double x;
  final double y;
  final double v;
}

class TrackingMapPainter extends CustomPainter {
  TrackingMapPainter({
    required this.transform,
    required this.nodes,
    required this.disturbedPairs,
    required this.defended,
    required this.track,
    required this.shadow,
    required this.showShadow,
    this.shadowSmoother,
    this.rti = const [],
    this.showRti = true,
    this.rtiSmoother,
    this.showHealth = false,
    this.nodeHealth = const {},
    this.operatorPos,
    this.operatorAccuracyM,
    this.operatorLive = false,
    this.fetchMarkers = const [],
    this.meshLinks = const [],
  });

  final FieldMapTransform transform;
  final List<NodePosition> nodes;
  final Set<String> disturbedPairs;
  final DefendedPoint defended;
  final TrackEstimate? track;
  final List<ShadowCell> shadow;
  final bool showShadow;

  /// Smoother for the shadow layer (null = raw values, e.g. tests
  /// that construct the painter directly).
  final HeatSmoother? shadowSmoother;

  /// Fused RTI disturbance image cells ([rtiImageLabel]).
  final List<RtiCell> rti;
  final bool showRti;

  /// Smoother for the RTI layer (separate instance: the two layers
  /// share the same cell grid, so their easing state must not mix).
  final HeatSmoother? rtiSmoother;

  /// When true, node dots are colored by link freshness instead of
  /// driver color. Disturbed nodes still glow amber on top.
  final bool showHealth;
  final Map<String, NodeHealthStatus> nodeHealth;

  /// Live "you are here" marker (v0.28.0, EXPERIMENTAL): operator
  /// position in field meters, or null when there is none to draw.
  /// [operatorAccuracyM] is the live GPS accuracy ring radius in
  /// meters (null = no ring, e.g. the simulated marker).
  /// [operatorLive] distinguishes the live fix (green) from the
  /// simulated fallback (blue, labeled SIM).
  final ({double x, double y})? operatorPos;
  final double? operatorAccuracyM;
  final bool operatorLive;

  /// Fetch ball marker (search & rescue): plotted at its GPS
  /// position with distance/bearing; edge-clamped with an arrow
  /// when offscreen at field zoom. Null = no honest position.
  final List<FetchMapMarker> fetchMarkers;

  /// Meshtastic mesh edges (green dashed), real reported links only.
  final List<MeshMapLink> meshLinks;

  static String _pairKey(String a, String b) {
    final ids = [a, b]..sort();
    return '${ids[0]}|${ids[1]}';
  }

  @override
  void paint(Canvas canvas, Size size) {
    final tr = transform;

    // Faint grid, adaptive step: 10 m at field scale, coarser
    // when zoomed far out so line count stays bounded (a fixed
    // 10 m step over a 3,000 km view painted ~300k lines as a
    // solid dark panel over the tiles — live Dec 14).
    final gridPaint = Paint()
      ..color = OutrideColors.border.withAlpha(80)
      ..strokeWidth = 1;
    final x0 = tr.toWorldX(0), x1 = tr.toWorldX(size.width);
    final y0 = tr.toWorldY(size.height), y1 = tr.toWorldY(0);
    var step = 10.0;
    while ((x1 - x0) / step > 120 || (y1 - y0) / step > 120) {
      step *= 10;
    }
    for (var gx = (x0 / step).floor() * step; gx <= x1; gx += step) {
      canvas.drawLine(tr.toScreen(gx, y0), tr.toScreen(gx, y1), gridPaint);
    }
    for (var gy = (y0 / step).floor() * step; gy <= y1; gy += step) {
      canvas.drawLine(tr.toScreen(x0, gy), tr.toScreen(x1, gy), gridPaint);
    }

    // Field boundary: convex hull of the nodes, lit in purple so the
    // watched area reads at a glance.
    if (nodes.length >= 2) {
      final hull = convexHull([for (final n in nodes) math.Point(n.x, n.y)]);
      final pts = [for (final h in hull) tr.toScreen(h.x, h.y)];
      final halo = Paint()
        ..color = OutrideColors.purple.withAlpha(45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 12
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      final edge = Paint()
        ..color = OutrideColors.purple.withAlpha(190)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      if (pts.length == 2) {
        canvas.drawLine(pts[0], pts[1], halo);
        canvas.drawLine(pts[0], pts[1], edge);
      } else if (pts.length >= 3) {
        final path = Path()..addPolygon(pts, true);
        canvas.drawPath(path, halo);
        canvas.drawPath(path, edge);
      }
    }

    // Shadow heat, pinned to the intruder: only cells near the current
    // track glow. No track, no heat — the lit boundary above carries the
    // "where we watch" information on its own. v0.30.1: discs are
    // smaller (less congested) and soft-edged (radial gradient, no
    // hard rim), and cell intensities ease in/out via the smoother
    // instead of popping between frames.
    final t0 = track;
    final shadowCells = shadowSmoother
            ?.smooth([for (final c in shadow) (x: c.x, y: c.y, v: c.v)]) ??
        [for (final c in shadow) (x: c.x, y: c.y, v: c.v)];
    if (showShadow && t0 != null && shadowCells.isNotEmpty) {
      // Heat halo radius in meters: gaussian falloff around the track.
      const sigmaM = 14.0;
      double falloff(({double x, double y, double v}) c) {
        final dx = c.x - t0.x, dy = c.y - t0.y;
        return math.exp(-(dx * dx + dy * dy) / (2 * sigmaM * sigmaM));
      }

      // Overlapping soft discs so cells blend into one continuous shadow.
      final r = 1.9 * tr.scale * 0.85;
      for (final c in shadowCells) {
        final fall = falloff(c);
        if (fall < 0.03) continue;
        final p = tr.toScreen(c.x, c.y);
        _drawSoftDisc(
            canvas, p, r, OutrideColors.amber, (c.v * 130 * fall).round());
      }
      // Hot core: redraw the strongest cells brighter for definition.
      for (final c in shadowCells) {
        if (c.v < 0.55) continue;
        final fall = falloff(c);
        if (fall < 0.03) continue;
        final p = tr.toScreen(c.x, c.y);
        _drawSoftDisc(canvas, p, r * 0.55, OutrideColors.orange,
            (c.v * 150 * fall).round());
      }
    }

    // Fused RTI disturbance image (rti_imaging_weights_spec): purple
    // probability-mass discs, drawn under the track dot. This is the
    // estimated disturbance location (ground projection) — never a
    // located object. v0.30.1: smaller, soft-edged, eased like shadow.
    final rtiCells =
        rtiSmoother?.smooth([for (final c in rti) (x: c.x, y: c.y, v: c.v)]) ??
            [for (final c in rti) (x: c.x, y: c.y, v: c.v)];
    if (showRti && rtiCells.isNotEmpty) {
      final rr = 1.7 * tr.scale * 0.85;
      for (final c in rtiCells) {
        final p = tr.toScreen(c.x, c.y);
        _drawSoftDisc(canvas, p, rr, OutrideColors.purple, (c.v * 110).round());
      }
      for (final c in rtiCells) {
        if (c.v < 0.55) continue;
        final p = tr.toScreen(c.x, c.y);
        _drawSoftDisc(
            canvas, p, rr * 0.55, OutrideColors.purple, (c.v * 170).round());
      }
    }

    // Links between every pair of nodes.
    final faintLink = Paint()
      ..color = OutrideColors.border
      ..strokeWidth = 1.5;
    final hotLink = Paint()
      ..color = OutrideColors.amber.withAlpha(220)
      ..strokeWidth = 3;
    for (var i = 0; i < nodes.length; i++) {
      for (var j = i + 1; j < nodes.length; j++) {
        final a = tr.toScreen(nodes[i].x, nodes[i].y);
        final b = tr.toScreen(nodes[j].x, nodes[j].y);
        final hot =
            disturbedPairs.contains(_pairKey(nodes[i].nodeId, nodes[j].nodeId));
        canvas.drawLine(a, b, hot ? hotLink : faintLink);
      }
    }

    // Defended point: red crosshair.
    final dp = tr.toScreen(defended.x, defended.y);
    final dpPaint = Paint()
      ..color = OutrideColors.red
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    canvas.drawCircle(dp, 11, dpPaint);
    canvas.drawLine(
        dp + const Offset(-17, 0), dp + const Offset(17, 0), dpPaint);
    canvas.drawLine(
        dp + const Offset(0, -17), dp + const Offset(0, 17), dpPaint);

    // Line from defended point to track.
    final t = track;
    if (t != null) {
      final tp = tr.toScreen(t.x, t.y);
      canvas.drawLine(
          dp,
          tp,
          Paint()
            ..color = OutrideColors.red.withAlpha(100)
            ..strokeWidth = 1.5);
    }

    // Nodes — driver-colored dots (one unified map for all radios),
    // amber when disturbed. With the health overlay on, the base color
    // is link freshness instead of driver color.
    final disturbedNodes = <String>{};
    for (final key in disturbedPairs) {
      disturbedNodes.addAll(key.split('|'));
    }
    for (final n in nodes) {
      final p = tr.toScreen(n.x, n.y);
      final hot = disturbedNodes.contains(n.nodeId);
      final healthColor = switch (nodeHealth[n.nodeId]) {
        NodeHealthStatus.ok => OutrideColors.green,
        NodeHealthStatus.degraded => OutrideColors.amber,
        NodeHealthStatus.dead => OutrideColors.red,
        _ => OutrideColors.muted,
      };
      final base = showHealth ? healthColor : driverColor(driverOf(n.nodeId));
      final color = hot ? OutrideColors.amber : base;
      canvas.drawCircle(p, 14, Paint()..color = color.withAlpha(45));
      // Radio silhouette — a Silvus 4200-style node box with two
      // antennas — as the map marker for a radio, not a dot.
      final antPaint = Paint()
        ..color = color
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
          p + const Offset(-4, -4), p + const Offset(-6, -12), antPaint);
      canvas.drawLine(
          p + const Offset(4, -4), p + const Offset(6, -12), antPaint);
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              Rect.fromCenter(
                  center: p + const Offset(0, 1), width: 13, height: 10),
              const Radius.circular(2)),
          Paint()..color = color);
      _label(canvas, n.callsign ?? shortNodeId(n.nodeId),
          p + const Offset(16, -24), OutrideColors.onDark);
      if (n.height >= 0.5) {
        _label(canvas, '${n.height.toStringAsFixed(0)}m',
            p + const Offset(16, -10), OutrideColors.muted);
      }
    }

    // Track dot — amber glow with white core.
    if (t != null) {
      final p = tr.toScreen(t.x, t.y);
      canvas.drawCircle(
          p, 18, Paint()..color = OutrideColors.amber.withAlpha(50));
      canvas.drawCircle(
          p, 10, Paint()..color = OutrideColors.amber.withAlpha(160));
      canvas.drawCircle(p, 5, Paint()..color = Colors.white);
      _label(canvas, 'TRACK', p + const Offset(16, 6), OutrideColors.amber);
      // Heading arrow — points along the track's compass heading
      // (0° = N = screen-up). Drawn only once the target has moved
      // enough for a heading estimate to exist.
      final hd = t.headingDeg;
      if (hd != null) {
        final a = hd * math.pi / 180;
        final dir = Offset(math.sin(a), -math.cos(a));
        final arrowPaint = Paint()
          ..color = OutrideColors.amber
          ..strokeWidth = 2.5
          ..strokeCap = StrokeCap.round;
        final tip = p + dir * 30;
        final base = p + dir * 14;
        canvas.drawLine(base, tip, arrowPaint);
        final perp = Offset(-dir.dy, dir.dx);
        canvas.drawLine(tip, tip - dir * 8 + perp * 4.5, arrowPaint);
        canvas.drawLine(tip, tip - dir * 8 - perp * 4.5, arrowPaint);
      }
    }

    // Fetch ball marker: orange ball + ring, faint line from the
    // reference (YOU / DEFENDED), distance/bearing label. When
    // the ball is kilometres out and the view is at field zoom,
    // the marker clamps to the map edge with its label — visible
    // and honest, never silently offscreen.
    // Meshtastic mesh links under the Fetch icons.
    for (final link in meshLinks) {
      final a = tr.toScreen(link.x1, link.y1);
      final b = tr.toScreen(link.x2, link.y2);
      final paint = Paint()
        ..color = OutrideColors.green.withAlpha(150)
        ..strokeWidth = 1.8;
      var len = (b - a).distance;
      if (len > 0) {
        // Clip dash work to roughly the viewport diagonal.
        len = math.min(len, size.width + size.height);
        final u = (b - a) / len;
        for (var d = 0.0; d < len; d += 14) {
          canvas.drawLine(a + u * d, a + u * math.min(d + 8, len), paint);
        }
      }
      if (link.label != null) {
        _label(canvas, link.label!, (a + b) / 2 + const Offset(4, -12),
            OutrideColors.green);
      }
    }
    var fetchIndex = 0;
    for (final fm in fetchMarkers) {
      final stack = fetchIndex++;
      final raw = tr.toScreen(fm.x, fm.y);
      const margin = 26.0;
      final clamped = Offset(
        raw.dx.clamp(margin, math.max(margin, size.width - margin)),
        raw.dy.clamp(margin, math.max(margin, size.height - margin)),
      );
      final offscreen = clamped != raw;
      // Primary Fetch purple; meshed other Fetches green.
      final color = fm.stale
          ? OutrideColors.muted
          : fm.primary
              ? OutrideColors.purple
              : fm.meshed
                  ? OutrideColors.green
                  : OutrideColors.purple;
      if (!offscreen && fm.referenceX != null && fm.referenceY != null) {
        canvas.drawLine(
          tr.toScreen(fm.referenceX!, fm.referenceY!),
          clamped,
          Paint()
            ..color = color.withAlpha(90)
            ..strokeWidth = 1.5,
        );
      }
      canvas.drawCircle(clamped, 15, Paint()..color = color.withAlpha(45));
      canvas.drawCircle(
          clamped,
          10,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.5);
      canvas.drawCircle(clamped, 4, Paint()..color = color);
      // Fetch-ball icon: sensor holes around the core.
      for (final o in const [
        Offset(-6, -5),
        Offset(6, -5),
        Offset(-6, 5),
        Offset(6, 5),
      ]) {
        canvas.drawCircle(clamped + o, 1.8, Paint()..color = color);
      }
      if (offscreen) {
        // Arrow from the clamped marker toward the true position.
        final dir = (raw - clamped);
        final len = dir.distance;
        if (len > 0) {
          final u = dir / len;
          final tip = clamped + u * 20;
          final perp = Offset(-u.dy, u.dx);
          final arrow = Paint()
            ..color = color
            ..strokeWidth = 2.5
            ..strokeCap = StrokeCap.round;
          canvas.drawLine(clamped + u * 11, tip, arrow);
          canvas.drawLine(tip, tip - u * 7 + perp * 4, arrow);
          canvas.drawLine(tip, tip - u * 7 - perp * 4, arrow);
        }
      }
      final labelW = _labelWidth(fm.label);
      final labelAt = Offset(
        (clamped.dx + 16 + labelW <= size.width
                ? clamped.dx + 16
                : clamped.dx - 16 - labelW)
            .clamp(4.0, math.max(4.0, size.width - labelW - 4)),
        (clamped.dy - 6 + stack * 14)
            .clamp(4.0, math.max(4.0, size.height - 16)),
      );
      _label(canvas, fm.label, labelAt, color);
    }

    // Operator marker (v0.28.0 live GPS, EXPERIMENTAL): "you are
    // here", drawn last so it sits on top of tracks and nodes. The
    // accuracy ring is the live GPS accuracy in meters, scaled to
    // screen pixels; the simulated marker has no ring and is
    // labeled SIM so it is never mistaken for a real fix.
    final op = operatorPos;
    if (op != null) {
      final p = tr.toScreen(op.x, op.y);
      final color = operatorLive ? OutrideColors.green : OutrideColors.blue;
      final acc = operatorAccuracyM;
      if (operatorLive && acc != null && acc > 0) {
        final rPx = acc * tr.scale;
        if (rPx >= 3) {
          canvas.drawCircle(p, rPx, Paint()..color = color.withAlpha(18));
          canvas.drawCircle(
              p,
              rPx,
              Paint()
                ..color = color.withAlpha(90)
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.5);
        }
      }
      canvas.drawCircle(p, 12, Paint()..color = color.withAlpha(45));
      canvas.drawCircle(p, 7, Paint()..color = color.withAlpha(160));
      canvas.drawCircle(p, 4, Paint()..color = Colors.white);
      _label(canvas, operatorLive ? 'YOU' : 'YOU · SIM',
          p + const Offset(16, 6), color);
    }
  }

  /// Soft-edged disc paint (v0.30.1): a radial gradient from the
  /// given alpha at the centre to transparent at the rim, so heat
  /// cells blend into one continuous shadow instead of showing
  /// hard disc edges.
  ///
  /// Cached (v0.31.1 perf): the old code built a fresh
  /// [ui.Gradient.radial] shader per disc per repaint, and the map
  /// repaints on every poll tick — dozens of fresh GPU shader
  /// allocations per second on a big desktop window. The cached
  /// shader is centred on [Offset.zero] and the disc is drawn
  /// translated to its position, so one paint serves every disc of
  /// the same color/alpha/radius. Radius is quantized to 1 px and
  /// alpha to 8-step buckets (invisible at these sizes) to keep
  /// the live key set tiny across zooms; the map is bounded and
  /// evicts oldest-first.
  static const int _kSoftDiscCacheMax = 256;
  static final Map<String, Paint> _softDiscPaints = {};

  static Paint _cachedSoftDisc(double r, Color color, int alpha) {
    final rq = r.round();
    final aq = (alpha ~/ 8) * 8;
    final key = '${color.toARGB32()}|$aq|$rq';
    var paint = _softDiscPaints[key];
    if (paint == null) {
      if (_softDiscPaints.length >= _kSoftDiscCacheMax) {
        _softDiscPaints.remove(_softDiscPaints.keys.first);
      }
      paint = Paint()
        ..shader = ui.Gradient.radial(
          Offset.zero,
          rq.toDouble(),
          [color.withAlpha(aq), color.withAlpha(0)],
        );
      _softDiscPaints[key] = paint;
    }
    return paint;
  }

  /// Draws one soft-edged disc at [p] using the cached gradient
  /// paint. A zero radius or zero alpha is invisible and skipped.
  void _drawSoftDisc(
      Canvas canvas, Offset p, double r, Color color, int alpha) {
    if (r <= 0 || alpha <= 0) return;
    final rq = r.round().toDouble();
    if (rq <= 0) return;
    canvas.save();
    canvas.translate(p.dx, p.dy);
    canvas.drawCircle(Offset.zero, rq, _cachedSoftDisc(r, color, alpha));
    canvas.restore();
  }

  double _labelWidth(String text) {
    final tp = TextPainter(
      text: TextSpan(
          text: text,
          style: const TextStyle(
            fontSize: 10,
            fontFamily: OutrideType.mono,
            letterSpacing: 1.2,
          )),
      textDirection: TextDirection.ltr,
    )..layout();
    return tp.width;
  }

  void _label(Canvas canvas, String text, Offset at, Color color) {
    final tp = TextPainter(
      text: TextSpan(
          text: text,
          style: TextStyle(
            color: color,
            fontSize: 10,
            fontFamily: OutrideType.mono,
            letterSpacing: 1.2,
          )),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, at);
  }

  /// Repaint only when something visible changed (v0.31.1 perf).
  ///
  /// The old `=> true` repainted the whole field canvas on every
  /// rebuild — and the app notifies 4x/second per poll tick plus
  /// once a second from the watchdog, so the map redrew (grid,
  /// heat discs, links, nodes) far more often than the picture
  /// changed. On a big desktop window that full-canvas repaint is
  /// what reads as choppy and sluggish. Every field that paint()
  /// reads is compared by value below; list identities are useless
  /// here (the solver hands the painter fresh lists every tick and
  /// [AppState.disturbedPairs] allocates a new set per access), so
  /// the comparisons are element-wise. [TrackEstimate.timestamp]
  /// is deliberately NOT compared — it changes on every solve even
  /// when the dot has not moved. The heat smoothers advance only
  /// inside paint(), so a still-easing fade keeps repainting until
  /// it settles; once settled and the inputs are unchanged, the
  /// previous frame is reused.
  @override
  bool shouldRepaint(covariant TrackingMapPainter old) {
    if (transform.scale != old.transform.scale ||
        transform.ox != old.transform.ox ||
        transform.oy != old.transform.oy) {
      return true;
    }
    if (showShadow != old.showShadow ||
        showRti != old.showRti ||
        showHealth != old.showHealth) {
      return true;
    }
    if (!_sameNodes(nodes, old.nodes)) return true;
    if (!_sameStringSet(disturbedPairs, old.disturbedPairs)) return true;
    if (defended.x != old.defended.x || defended.y != old.defended.y) {
      return true;
    }
    if (!_sameTrack(track, old.track)) return true;
    if (!_sameShadow(shadow, old.shadow)) return true;
    if (!_sameRti(rti, old.rti)) return true;
    if (!_sameNodeHealth(nodeHealth, old.nodeHealth)) return true;
    if (operatorPos != old.operatorPos ||
        operatorAccuracyM != old.operatorAccuracyM ||
        operatorLive != old.operatorLive) {
      return true;
    }
    if (!_sameFetch(fetchMarkers, old.fetchMarkers)) return true;
    if (!_sameMesh(meshLinks, old.meshLinks)) return true;
    if (shadowSmoother?.settling ?? false) return true;
    if (rtiSmoother?.settling ?? false) return true;
    return false;
  }

  static bool _sameFetch(List<FetchMapMarker> a, List<FetchMapMarker> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _sameMesh(List<MeshMapLink> a, List<MeshMapLink> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _sameNodes(List<NodePosition> a, List<NodePosition> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i], y = b[i];
      if (x.nodeId != y.nodeId ||
          x.x != y.x ||
          x.y != y.y ||
          x.height != y.height ||
          x.callsign != y.callsign) {
        return false;
      }
    }
    return true;
  }

  static bool _sameStringSet(Set<String> a, Set<String> b) {
    if (a.length != b.length) return false;
    for (final s in a) {
      if (!b.contains(s)) return false;
    }
    return true;
  }

  /// Track position + heading only: paint() draws the dot at
  /// (x, y) and the heading arrow from headingDeg. The timestamp
  /// changes on every solve and must not force a repaint by itself.
  static bool _sameTrack(TrackEstimate? a, TrackEstimate? b) {
    if (a == null || b == null) return a == b;
    return a.x == b.x && a.y == b.y && a.headingDeg == b.headingDeg;
  }

  static bool _sameShadow(List<ShadowCell> a, List<ShadowCell> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].x != b[i].x || a[i].y != b[i].y || a[i].v != b[i].v) {
        return false;
      }
    }
    return true;
  }

  static bool _sameRti(List<RtiCell> a, List<RtiCell> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].x != b[i].x || a[i].y != b[i].y || a[i].v != b[i].v) {
        return false;
      }
    }
    return true;
  }

  static bool _sameNodeHealth(
      Map<String, NodeHealthStatus> a, Map<String, NodeHealthStatus> b) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (b[e.key] != e.value) return false;
    }
    return true;
  }
}

/// Compass rose overlay for the tracking map. The map is north-up, so
/// this is a fixed orientation reference — not a live magnetometer
/// reading. Kept static on purpose: no new sensor permissions, no
/// calibration UX, nothing to go wrong in the field.
class _CompassRose extends StatelessWidget {
  const _CompassRose();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 60,
      height: 60,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: OutrideColors.surface2.withAlpha(210),
        border: Border.all(color: OutrideColors.border, width: 1),
      ),
      child: CustomPaint(painter: _CompassRosePainter()),
    );
  }
}

class _CompassRosePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2 - 3;

    // Tick marks every 45°; cardinal ticks run longer.
    final tickPaint = Paint()
      ..color = OutrideColors.muted
      ..strokeWidth = 1.5;
    for (var i = 0; i < 8; i++) {
      final a = i * math.pi / 4;
      final dir = Offset(math.sin(a), -math.cos(a));
      final inner = i % 2 == 0 ? r - 8 : r - 5;
      canvas.drawLine(c + dir * inner, c + dir * r, tickPaint);
    }

    // North pointer triangle.
    final northPaint = Paint()..color = OutrideColors.amber;
    canvas.drawPath(
      Path()
        ..moveTo(c.dx, c.dy - r + 2)
        ..lineTo(c.dx - 4.5, c.dy - 8)
        ..lineTo(c.dx + 4.5, c.dy - 8)
        ..close(),
      northPaint,
    );

    _cardinal(canvas, c, r, 'N', 0, OutrideColors.amber);
    _cardinal(canvas, c, r, 'E', 90, OutrideColors.onDark);
    _cardinal(canvas, c, r, 'S', 180, OutrideColors.muted);
    _cardinal(canvas, c, r, 'W', 270, OutrideColors.muted);
  }

  void _cardinal(Canvas canvas, Offset c, double r, String label, double deg,
      Color color) {
    final a = deg * math.pi / 180;
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.bold,
          fontFamily: OutrideType.mono,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final pos = c + Offset(math.sin(a), -math.cos(a)) * (r - 15);
    tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant _CompassRosePainter old) => false;
}
