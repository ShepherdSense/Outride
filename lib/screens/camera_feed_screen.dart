/// Sensors → Camera (Dec 14 2026, Jeremy): the universal
/// camera feed as its OWN sensor, separate from the Drone
/// sensor. Any USB camera plugged in auto-connects through
/// [UniversalCameraHub] and pipes in here as a live tile;
/// multiple cameras split the screen, one tile each. Tap a
/// tile for full-screen, tap again to return to the grid.
///
/// Honest scope: tiles show the real frames. Sightings stay
/// motion-only (class `motion`) until a class detector
/// lands; corroboration-only, never person ID, RF tripwire
/// untouched.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/drone_stream.dart';
import '../services/oak_bridge_feed.dart';
import '../services/oak_network_discovery.dart';
import '../services/picam_network_discovery.dart';
import '../services/universal_camera_hub.dart';
import '../services/uvc_camera_feed.dart';
import '../theme.dart';
import '../widgets/eud_camera_tile.dart';

class CameraFeedScreen extends StatefulWidget {
  const CameraFeedScreen({super.key, this.feedsOverride, this.picamOverride});

  /// Test seam: render these feeds instead of the live hub.
  final List<UvcCameraFeed>? feedsOverride;

  /// Test seam: render these PiCams instead of discovered ones.
  final List<PiCamDevice>? picamOverride;

  @override
  State<CameraFeedScreen> createState() => _CameraFeedScreenState();
}

/// Snap a tile position/size to the 20 px layout grid.
double snapTileValue(double v) => (v / 20).round() * 20.0;

/// Auto-fit (Dec 15, OAK4-D off-canvas): a saved rect that sits
/// entirely below/right of the viewport (stale layout, window
/// shrunk, tile discovered late) is rehomed to its default
/// grid slot instead of hiding off-canvas. Partially visible
/// rects are clamped so at least the header stays reachable.
Rect fitTileRect(Rect r, Rect home, Size viewport) {
  if (r.top >= viewport.height ||
      r.left >= viewport.width ||
      r.bottom <= 0 ||
      r.right <= 0 ||
      !r.width.isFinite ||
      !r.height.isFinite ||
      r.width <= 0 ||
      r.height <= 0) {
    return home;
  }
  final w = r.width
      .clamp(viewport.width < 240 ? viewport.width : 240.0, viewport.width);
  final h = r.height
      .clamp(viewport.height < 180 ? viewport.height : 180.0, viewport.height);
  return Rect.fromLTWH(
      r.left.clamp(0.0, (viewport.width - 120).clamp(0.0, double.infinity)),
      r.top.clamp(0.0, (viewport.height - 60).clamp(0.0, double.infinity)),
      w,
      h);
}

class _CameraFeedScreenState extends State<CameraFeedScreen> {
  String? _focusedFeedId;
  // Freeform tile layout (Jeremy Dec 15): drag header to move,
  // corner handle to resize, 20 px snap, persisted per camera id.
  final Map<String, Rect> _layout = {};
  final List<String> _zOrder = [];
  // List-first (Jeremy Dec 15): cameras start DEACTIVATED in a
  // list; ACTIVATE deploys that camera's tile. Persisted active
  // ids only. Deactivated = no tile child mounted, no display
  // decode/GPU churn; UVC capture stops too.
  final Set<String> _activeTiles = {};
  bool _loaded = false;
  Rect? _gestureStartRect;
  Offset? _gestureStartPos;

  @override
  void initState() {
    super.initState();
    if (widget.feedsOverride == null) {
      UniversalCameraHub.acquire();
      UniversalCameraHub.addListener(_onHubChanged);
    }
    _loadLayout();
  }

  Future<void> _loadLayout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('camera_tile_layout_v1');
      if (!mounted) return;
      final j = raw == null
          ? const <String, dynamic>{}
          : jsonDecode(raw) as Map<String, dynamic>;
      setState(() {
        _activeTiles
          ..clear()
          ..addAll(prefs.getStringList('camera_tile_active_v1') ?? const []);
        for (final e in j.entries) {
          final v = (e.value as List).cast<num>();
          _layout[e.key] = Rect.fromLTWH(v[0].toDouble(), v[1].toDouble(),
              v[2].toDouble(), v[3].toDouble());
        }
        _zOrder
          ..clear()
          ..addAll((prefs.getStringList('camera_tile_zorder_v1') ?? const []));
        _loaded = true;
      });
      _applyOffToFeeds();
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  Future<void> _saveLayout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          'camera_tile_layout_v1',
          jsonEncode({
            for (final e in _layout.entries)
              e.key: [e.value.left, e.value.top, e.value.width, e.value.height]
          }));
      await prefs.setStringList('camera_tile_zorder_v1', _zOrder);
    } catch (_) {}
  }

  Future<void> _resetLayout() async {
    setState(() {
      _layout.clear();
      _zOrder.clear();
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('camera_tile_layout_v1');
    await prefs.remove('camera_tile_zorder_v1');
  }

  Future<void> _saveOffTiles() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('camera_tile_active_v1', _activeTiles.toList());
    } catch (_) {}
  }

  void _applyOffToFeeds() {
    final feeds = widget.feedsOverride ?? UniversalCameraHub.cameraFeeds;
    for (final f in feeds) {
      final on = _activeTiles.contains(f.feedId);
      // Always enqueue: f.enabled flips inside the serialized
      // chain, so gating on it can drop the latest toggle and
      // leave a deactivated camera capturing (review blocker).
      f.setEnabled(on);
    }
  }

  final Set<String> _toggling = {};
  void _toggleTile(String id) {
    if (!_loaded || _toggling.contains(id)) return;
    _toggling.add(id);
    setState(() {
      if (!_activeTiles.remove(id)) {
        _activeTiles.add(id);
      } else if (_focusedFeedId == id) {
        _focusedFeedId = null;
      }
    });
    _saveOffTiles();
    // Defer capture start/stop + tile mount work a frame and
    // lock re-toggle briefly: rapid toggle churn locked up /
    // crashed the GPU driver path (Dec 15).
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _applyOffToFeeds();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      _toggling.remove(id);
      if (mounted) setState(() {});
    });
  }

  void _allTilesOff() {
    setState(() {
      _activeTiles.clear();
      _focusedFeedId = null;
    });
    _saveOffTiles();
    _applyOffToFeeds();
  }

  @override
  void dispose() {
    if (widget.feedsOverride == null) {
      UniversalCameraHub.removeListener(_onHubChanged);
      UniversalCameraHub.release();
    }
    super.dispose();
  }

  void _onHubChanged() {
    if (_loaded) _applyOffToFeeds();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      // Never mount stream children before persisted off-state
      // loads (review blocker: off cameras decoded/spawned).
      return const Center(
          child: Text('Loading cameras…',
              style: TextStyle(color: OutrideColors.muted)));
    }
    final feeds = widget.feedsOverride ?? UniversalCameraHub.cameraFeeds;
    if (_focusedFeedId != null &&
        (!_activeTiles.contains(_focusedFeedId) ||
            !feeds.any((f) => f.feedId == _focusedFeedId))) {
      _focusedFeedId = null;
    }
    final focused = _focusedFeedId == null
        ? null
        : feeds.where((f) => f.feedId == _focusedFeedId).firstOrNull;
    final tiles = <({String id, String label, Widget child})>[
      if (widget.feedsOverride == null)
        for (final oak in UniversalCameraHub.oakDevices)
          (id: oak.feedId, label: oak.model, child: _oakTile(oak)),
      for (final cam in widget.picamOverride ??
          (widget.feedsOverride == null
              ? UniversalCameraHub.picamDevices
              : const <PiCamDevice>[]))
        (id: cam.feedId, label: cam.label, child: _picamTile(cam)),
      if (widget.feedsOverride == null)
        for (final eud in UniversalCameraHub.eudDevices)
          (id: eud.feedId, label: eud.name, child: EudCameraTile(device: eud)),
      if (widget.feedsOverride == null && Platform.isAndroid)
        (
          id: 'eud-control',
          label: 'EUD camera',
          child: const EudCameraControlTile()
        ),
      if (widget.feedsOverride == null)
        (id: 'oak-usb', label: 'OAK-D Pro (USB)', child: const _UsbOakTile()),
      for (final f in feeds)
        (id: f.feedId, label: f.camera.name, child: _tile(f)),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(children: [
            Expanded(
              child: Text(
                feeds.isEmpty && tiles.length <= 2
                    ? UniversalCameraHub.statusLine
                    : '${tiles.length} camera${tiles.length == 1 ? '' : 's'} listed, '
                        '${tiles.where((t) => _activeTiles.contains(t.id)).length} active — '
                        'ACTIVATE deploys a tile. Drag bar to move, corner to resize. '
                        'Motion-only sightings; corroboration only.',
                style:
                    const TextStyle(color: OutrideColors.muted, fontSize: 13),
              ),
            ),
            if (tiles.any((t) => _activeTiles.contains(t.id)))
              TextButton(onPressed: _allTilesOff, child: const Text('ALL OFF')),
            TextButton(
                onPressed: _resetLayout, child: const Text('RESET LAYOUT')),
          ]),
        ),
        // Camera list first: every camera deactivated until
        // ACTIVATE deploys its tile below.
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 220),
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final t in tiles)
                ListTile(
                  dense: true,
                  leading: Icon(
                      _activeTiles.contains(t.id)
                          ? Icons.videocam
                          : Icons.videocam_off,
                      color: _activeTiles.contains(t.id)
                          ? Colors.amber
                          : Colors.white38),
                  title: Text(t.label,
                      style: const TextStyle(color: Colors.white)),
                  subtitle: Text(
                      _activeTiles.contains(t.id)
                          ? 'ACTIVE — tile deployed'
                          : 'DEACTIVATED — no tile; remote cameras may still sense',
                      style: const TextStyle(color: Colors.white54)),
                  trailing: TextButton(
                    key: ValueKey('activate-${t.id}'),
                    onPressed: _toggling.contains(t.id)
                        ? null
                        : () => _toggleTile(t.id),
                    child: Text(_activeTiles.contains(t.id)
                        ? 'DEACTIVATE'
                        : 'ACTIVATE'),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: focused != null
              ? Stack(children: [
                  Offstage(
                      child: _canvas(tiles
                          .where((t) => _activeTiles.contains(t.id))
                          .toList())),
                  _tile(focused, fullScreen: true),
                ])
              : tiles.isEmpty
                  ? const Center(
                      child: Text(
                          'No USB camera connected. Plug one in — it appears in the list automatically.',
                          style: TextStyle(color: OutrideColors.muted)))
                  : !tiles.any((t) => _activeTiles.contains(t.id))
                      ? const Center(
                          child: Text(
                              'All cameras deactivated. ACTIVATE one above to deploy its tile.',
                              style: TextStyle(color: OutrideColors.muted)))
                      : _canvas(tiles
                          .where((t) => _activeTiles.contains(t.id))
                          .toList()),
        ),
      ],
    );
  }

  Widget _canvas(List<({String id, String label, Widget child})> tiles) {
    // Z-order: persisted order first, new tiles on top in arrival order.
    final ordered = [...tiles]..sort((a, b) {
        final ia = _zOrder.indexOf(a.id), ib = _zOrder.indexOf(b.id);
        final za = ia < 0 ? 999 : ia, zb = ib < 0 ? 999 : ib;
        if (za != zb) return za.compareTo(zb);
        return tiles.indexOf(a).compareTo(tiles.indexOf(b));
      });
    return LayoutBuilder(builder: (context, c) {
      final cols = c.maxWidth > 700 ? 2 : 1;
      final rows = (tiles.length / cols).ceil().clamp(1, 99);
      final defW = snapTileValue(c.maxWidth / cols - 12);
      // Auto-fit defaults: every tile visible in the viewport
      // without scrolling (5 tiles used to overflow 3 rows deep
      // and the OAK4-D hid below the fold).
      var defH = snapTileValue(defW * 0.62 + 60);
      final fitH = snapTileValue(c.maxHeight / rows - 12);
      if (fitH >= 180 && fitH < defH) defH = fitH;
      Rect homeFor(int i) => Rect.fromLTWH(6 + (i % cols) * (defW + 6),
          6 + (i ~/ cols) * (defH + 6), defW, defH);
      // Materialize default rects keyed by id on first sight so
      // z-order changes never move unmoved tiles (review blocker).
      for (var i = 0; i < tiles.length; i++) {
        _layout.putIfAbsent(tiles[i].id, () => homeFor(i));
      }
      Rect rectFor(int i, String id) {
        final idx = tiles.indexWhere((t) => t.id == id);
        final fitted = fitTileRect(_layout[id]!, homeFor(idx < 0 ? i : idx),
            Size(c.maxWidth, c.maxHeight));
        if (fitted != _layout[id]) {
          _layout[id] = fitted; // self-heal stale layout, persist next save
          WidgetsBinding.instance.addPostFrameCallback((_) => _saveLayout());
        }
        return fitted;
      }

      var canvasH = c.maxHeight;
      for (var i = 0; i < ordered.length; i++) {
        final r = rectFor(i, ordered[i].id);
        if (r.bottom + 12 > canvasH) canvasH = r.bottom + 12;
      }
      return SingleChildScrollView(
        child: SizedBox(
          height: canvasH,
          child: Stack(children: [
            for (var i = 0; i < ordered.length; i++)
              _movableTile(ordered[i], rectFor(i, ordered[i].id), c.maxWidth),
          ]),
        ),
      );
    });
  }

  Widget _movableTile(
      ({String id, String label, Widget child}) tile, Rect r, double maxW) {
    void bringFront() {
      _zOrder
        ..remove(tile.id)
        ..add(tile.id);
    }

    return Positioned(
      key: ValueKey('tile-${tile.id}'),
      left: r.left,
      top: r.top,
      width: r.width,
      height: r.height,
      child: Container(
        decoration: BoxDecoration(
            color: Colors.black,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white24)),
        child: Stack(children: [
          Column(children: [
            GestureDetector(
              // Drag handle: touch + mouse (pan works for both).
              onPanStart: (d) => setState(() {
                bringFront();
                _gestureStartRect = r;
                _gestureStartPos = d.globalPosition;
              }),
              onPanUpdate: (d) => setState(() {
                final start = _gestureStartRect ?? r;
                final total =
                    d.globalPosition - (_gestureStartPos ?? d.globalPosition);
                _layout[tile.id] = Rect.fromLTWH(
                    snapTileValue(start.left + total.dx)
                        .clamp(0, (maxW - 120).clamp(0, double.infinity)),
                    snapTileValue(
                        (start.top + total.dy).clamp(0, double.infinity)),
                    start.width,
                    start.height);
              }),
              onPanEnd: (_) => _saveLayout(),
              child: Container(
                height: 28,
                width: double.infinity,
                color: Colors.white10,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                alignment: Alignment.centerLeft,
                child: Row(children: [
                  Expanded(
                    child: Text('⠿ ${tile.label}',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12)),
                  ),
                  const Text('ON',
                      style: TextStyle(
                          color: Colors.amber,
                          fontSize: 11,
                          fontWeight: FontWeight.w700)),
                  IconButton(
                    key: ValueKey('power-${tile.id}'),
                    tooltip: 'Deactivate ${tile.label}',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 28),
                    icon: const Icon(Icons.power_settings_new,
                        size: 18, color: Colors.amber),
                    onPressed: _toggling.contains(tile.id)
                        ? null
                        : () => _toggleTile(tile.id),
                  ),
                ]),
              ),
            ),
            Expanded(
              child: ClipRect(
                child: tile.child,
              ),
            ),
          ]),
          Positioned(
            right: 0,
            bottom: 0,
            child: GestureDetector(
              onPanStart: (d) => setState(() {
                bringFront();
                _gestureStartRect = r;
                _gestureStartPos = d.globalPosition;
              }),
              onPanUpdate: (d) => setState(() {
                final start = _gestureStartRect ?? r;
                final total =
                    d.globalPosition - (_gestureStartPos ?? d.globalPosition);
                _layout[tile.id] = Rect.fromLTWH(
                    start.left,
                    start.top,
                    snapTileValue(start.width + total.dx)
                        .clamp(maxW < 240 ? maxW : 240.0, maxW),
                    snapTileValue((start.height + total.dy).clamp(180, 1200)));
              }),
              onPanEnd: (_) => _saveLayout(),
              child: const MouseRegion(
                cursor: SystemMouseCursors.resizeDownRight,
                child: SizedBox(
                  width: 36,
                  height: 36,
                  child:
                      Icon(Icons.open_in_full, size: 16, color: Colors.amber),
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _oakTile(OakNetworkDevice oak) {
    return Padding(
      key: ValueKey(oak.feedId),
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          color: Colors.black,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _OakSnapshot(ip: oak.ip)),
              const SizedBox(height: 8),
              Text(
                '${oak.model} · ${oak.ip} · ETHERNET CONNECTED · '
                'OS ${oak.os ?? '?'} · agent ${oak.agentVersion ?? '?'}',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Auto-discovered PiCam tile: RTSP via media_kit, MJPEG
  /// via the same drop-never-queue decoder as the OAK tile.
  /// No picking — every verified LAN camera tiles itself.
  Widget _picamTile(PiCamDevice cam) {
    return Padding(
      key: ValueKey(cam.feedId),
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          color: Colors.black,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                  child: cam.kind == PiCamKind.rtsp
                      ? _PiCamRtspTile(url: cam.url)
                      : _OakSnapshot(
                          ip: cam.ip,
                          port: 8080,
                          url: cam.url,
                          waitingText: 'PiCam MJPEG stream dropped — '
                              'retrying automatically…',
                        )),
              const SizedBox(height: 8),
              Text(
                '${cam.label} · AUTO-DISCOVERED · '
                'corroboration only',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _tile(UvcCameraFeed feed, {bool fullScreen = false}) {
    return Padding(
      key: ValueKey(feed.feedId),
      padding: const EdgeInsets.all(6),
      child: GestureDetector(
        onTap: () =>
            setState(() => _focusedFeedId = fullScreen ? null : feed.feedId),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            fit: StackFit.expand,
            children: [
              const ColoredBox(color: Colors.black),
              _LiveFrame(feed: feed),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  color: Colors.black54,
                  child: ValueListenableBuilder<double>(
                    valueListenable: feed.frameFps,
                    builder: (_, fps, __) => Text(
                      '${feed.camera.name} · ${fps.toStringAsFixed(0)} fps · '
                      '${feed.startError != null ? 'FAILED: ${feed.startError}' : feed.running ? 'LIVE' : 'CONNECTING…'}'
                      '${fullScreen ? ' · tap to return to grid' : ''}',
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w700),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Renders a feed's latest RGB frame, decoded to an image.
/// Frame rate follows the feed poll (4 fps) — a live view,
/// honestly not broadcast video.
/// Global cap on concurrent tile decodes. Dec 14 crash:
/// igd10um64xe.DLL (Intel GPU driver) AV at 30 fps x multiple
/// full-res tiles churning GPU textures via codec resize.
/// At most 2 decodes in flight app-wide; extra frames drop.
class _DecodeGate {
  static int _inFlight = 0;
  static bool tryAcquire() {
    if (_inFlight >= 2) return false;
    _inFlight++;
    return true;
  }

  static void release() {
    if (_inFlight > 0) _inFlight--;
  }
}

/// Adaptive per-tile decode interval: 33 ms (30 fps) target,
/// backs off x2 (max 200 ms) when a decode overruns, recovers
/// gradually. Stability over headline fps, measured label
/// stays honest.
class _AdaptiveInterval {
  int ms = 33;
  DateTime? _lastStart;
  bool due() {
    final last = _lastStart;
    return last == null || DateTime.now().difference(last).inMilliseconds >= ms;
  }

  void started() => _lastStart = DateTime.now();
  void finished(int decodeMs) {
    if (decodeMs > 66 && ms < 200) {
      ms = (ms * 2).clamp(33, 200);
    } else if (decodeMs < 33 && ms > 33) {
      ms = (ms * 2 ~/ 3).clamp(33, 200);
    }
  }
}

class _LiveFrame extends StatefulWidget {
  const _LiveFrame({required this.feed});

  final UvcCameraFeed feed;

  @override
  State<_LiveFrame> createState() => _LiveFrameState();
}

class _LiveFrameState extends State<_LiveFrame> {
  ui.Image? _image;
  bool _decoding = false;
  final _interval = _AdaptiveInterval();

  @override
  void initState() {
    super.initState();
    widget.feed.latestFrame.addListener(_onFrame);
    _onFrame();
  }

  @override
  void didUpdateWidget(_LiveFrame old) {
    super.didUpdateWidget(old);
    if (!identical(old.feed, widget.feed)) {
      try {
        old.feed.latestFrame.removeListener(_onFrame);
      } catch (_) {}
      _image?.dispose();
      _image = null;
      widget.feed.latestFrame.addListener(_onFrame);
      _onFrame();
    }
  }

  @override
  void dispose() {
    try {
      widget.feed.latestFrame.removeListener(_onFrame);
    } catch (_) {}
    _image?.dispose();
    super.dispose();
  }

  void _onFrame() {
    final frame = widget.feed.latestFrame.value;
    if (frame == null || _decoding) return;
    if (frame.width <= 0 || frame.height <= 0) return;
    if (frame.rgbaBytes == null &&
        frame.rgbBytes.length < frame.width * frame.height * 3) {
      return;
    }
    if (frame.rgbaBytes != null &&
        frame.rgbaBytes!.length < frame.width * frame.height * 4) {
      return; // truncated frame: skip, never wedge the tile
    }
    if (!_interval.due() || !_DecodeGate.tryAcquire()) return;
    _decoding = true;
    _interval.started();
    final sw = Stopwatch()..start();
    final rgba = frame.rgbaBytes ??
        () {
          final out = Uint8List(frame.width * frame.height * 4);
          final rgb = frame.rgbBytes;
          final n = frame.width * frame.height;
          for (var i = 0; i < n; i++) {
            out[i * 4] = rgb[i * 3];
            out[i * 4 + 1] = rgb[i * 3 + 1];
            out[i * 4 + 2] = rgb[i * 3 + 2];
            out[i * 4 + 3] = 255;
          }
          return out;
        }();
    // decodeImageFromPixels with targetWidth: engine scales
    // without ImmutableBuffer/codec texture churn that crashed
    // the Intel driver (Dec 14). Tile cap 854 wide.
    try {
      ui.decodeImageFromPixels(
        rgba,
        frame.width,
        frame.height,
        ui.PixelFormat.rgba8888,
        (image) {
          sw.stop();
          _interval.finished(sw.elapsedMilliseconds);
          _decoding = false;
          _DecodeGate.release();
          if (!mounted) {
            image.dispose();
            return;
          }
          final old = _image;
          setState(() => _image = image);
          // Dispose after the frame paints, never while the
          // old texture may still be on screen.
          if (old != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
          }
        },
        targetWidth: frame.width > 854 ? 854 : frame.width,
      );
    } catch (_) {
      _decoding = false;
      _DecodeGate.release();
    }
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null) {
      return const Center(
        child: Text('Waiting for frames…',
            style: TextStyle(color: OutrideColors.muted)),
      );
    }
    return RawImage(image: image, fit: BoxFit.cover);
  }
}

/// OAK tile: MJPEG stream from the stream app (30 fps target),
/// JPEG frames decoded drop-never-queue; measured fps shown.
/// Falls back to honest placeholder when no stream app answers.
class _OakSnapshot extends StatefulWidget {
  const _OakSnapshot(
      {required this.ip, this.port = 8080, this.url, this.waitingText});
  final String ip;
  final int port;

  /// Full MJPEG URL override (PiCam discovered path); default
  /// is the OAK stream app's /stream.
  final String? url;
  final String? waitingText;
  @override
  State<_OakSnapshot> createState() => _OakSnapshotState();
}

class _OakSnapshotState extends State<_OakSnapshot> {
  ui.Image? _image;
  HttpClient? _client;
  StreamSubscription<List<int>>? _sub;
  bool _decoding = false;
  final _interval = _AdaptiveInterval();
  bool _failed = false;
  int _fpsCount = 0;
  DateTime _fpsStart = DateTime.now();
  double _fps = 0;
  int _gen = 0; // stale connect/retry generations never stack streams

  @override
  void initState() {
    super.initState();
    _connect();
  }

  @override
  void didUpdateWidget(_OakSnapshot old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url || old.ip != widget.ip) {
      _gen++;
      _sub?.cancel();
      _client?.close(force: true);
      _connect();
    }
  }

  @override
  void dispose() {
    _gen++;
    _sub?.cancel();
    _client?.close(force: true);
    _image?.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final gen = ++_gen;
    final client = HttpClient();
    _client = client;
    client.connectionTimeout = const Duration(seconds: 3);
    try {
      final req = await client.getUrl(
          Uri.parse(widget.url ?? 'http://${widget.ip}:${widget.port}/stream'));
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (gen != _gen || !mounted) {
        client.close(force: true);
        return;
      }
      if (resp.statusCode != 200) throw StateError('stream ${resp.statusCode}');
      final buf = <int>[];
      _sub = resp.listen((chunk) {
        buf.addAll(chunk);
        // Hard cap: corrupt/truncated stream can never grow
        // the buffer unbounded on the UI isolate.
        if (buf.length > 524288) {
          final soi = _find(buf, const [0xFF, 0xD8], buf.length - 262144);
          buf.removeRange(0, soi > 0 ? soi : buf.length);
        }
        // Keep only the newest complete JPEG; skip copies
        // while a decode is in flight (drop, never queue).
        Uint8List? newest;
        while (true) {
          final soi = _find(buf, const [0xFF, 0xD8]);
          if (soi < 0) {
            if (buf.length > 65536) buf.clear();
            break;
          }
          final eoi = _find(buf, const [0xFF, 0xD9], soi + 2);
          if (eoi < 0) {
            if (soi > 0) buf.removeRange(0, soi);
            break;
          }
          if (!_decoding) {
            newest = Uint8List.fromList(buf.sublist(soi, eoi + 2));
          }
          buf.removeRange(0, eoi + 2);
        }
        if (newest != null) _decode(newest);
      }, onError: (_) {
        if (gen == _gen) _retry();
      }, onDone: () {
        if (gen == _gen) _retry();
      });
    } catch (_) {
      if (gen == _gen) _retry();
    }
  }

  int _find(List<int> buf, List<int> pat, [int from = 0]) {
    for (var i = from; i + 1 < buf.length; i++) {
      if (buf[i] == pat[0] && buf[i + 1] == pat[1]) return i;
    }
    return -1;
  }

  void _retry() {
    if (!mounted) return;
    final gen = ++_gen; // onError+onDone both firing = one retry
    setState(() => _failed = _image == null);
    Future<void>.delayed(const Duration(seconds: 3), () {
      if (mounted && gen == _gen) _connect();
    });
  }

  Future<void> _decode(Uint8List jpg) async {
    if (_decoding || !_interval.due() || !_DecodeGate.tryAcquire()) {
      return; // drop, never queue
    }
    _decoding = true;
    _interval.started();
    final sw = Stopwatch()..start();
    var released = false;
    void releaseOnce() {
      if (!released) {
        released = true;
        _DecodeGate.release();
      }
    }

    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(jpg, targetWidth: 854);
      final info = await codec.getNextFrame();
      final image = info.image;
      sw.stop();
      _interval.finished(sw.elapsedMilliseconds);
      _decoding = false;
      releaseOnce();
      if (!mounted) {
        image.dispose();
        return;
      }
      _fpsCount++;
      final now = DateTime.now();
      final ms = now.difference(_fpsStart).inMilliseconds;
      if (ms >= 1000) {
        _fps = _fpsCount * 1000 / ms;
        _fpsCount = 0;
        _fpsStart = now;
      }
      final old = _image;
      setState(() {
        _image = image;
        _failed = false;
      });
      if (old != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
    } catch (_) {
      _decoding = false; // one bad JPEG never wedges the tile
      releaseOnce();
    } finally {
      codec?.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null) {
      return Text(
        _failed
            ? (widget.waitingText ??
                'No stream app on the OAK yet — deploy tools/oak4_stream '
                    'with oakctl; its live feed then shows here.')
            : 'Connecting to stream…',
        style: const TextStyle(color: Colors.white70, fontSize: 13),
      );
    }
    return Stack(
      children: [
        RawImage(
            image: image,
            width: double.infinity,
            height: double.infinity,
            fit: BoxFit.cover),
        Positioned(
          right: 6,
          top: 6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            color: Colors.black54,
            child: Text('${_fps.toStringAsFixed(0)} fps',
                style: const TextStyle(color: Colors.white, fontSize: 12)),
          ),
        ),
      ],
    );
  }
}

/// USB OAK-D Pro (DepthAI/Movidius — NOT a UVC camera): tile
/// fed by tools/oak_usb_bridge on 127.0.0.1:49164 (MJPEG +
/// spatial detections -> UDP 49160). Auto-connect: probes the
/// bridge, spawns it (python + script beside the app) when
/// absent; bridge itself waits/reconnects for the USB device.
class _UsbOakTile extends StatefulWidget {
  const _UsbOakTile();
  @override
  State<_UsbOakTile> createState() => _UsbOakTileState();
}

class _UsbOakTileState extends State<_UsbOakTile> {
  Timer? _timer;
  bool _bridgeUp = false;
  bool _cameraLive = false;
  String? _bridgeError;
  bool _spawning = false;
  DateTime? _lastSpawn;
  // Per-camera mounting toggle (default OFF): Jeremy may mount
  // this OAK upside down; rotation is his choice, not a hard fix.
  bool _rotate180 = false;

  @override
  void initState() {
    super.initState();
    _loadRotate();
    _probe();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _probe());
  }

  Future<void> _loadRotate() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() => _rotate180 = prefs.getBool('oak_usb_rotate_180') ?? false);
    _pushRotate();
  }

  Future<void> _pushRotate() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(Uri.parse(
          'http://127.0.0.1:$oakBridgeStatusPort/rotate?on=${_rotate180 ? 1 : 0}'));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>();
    } catch (_) {
      // Bridge not up yet: spawn args carry the setting instead.
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _toggleRotate() async {
    setState(() => _rotate180 = !_rotate180);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('oak_usb_rotate_180', _rotate180);
    await _pushRotate();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _probe() async {
    var up = false;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$oakBridgeStatusPort/status'));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      up = resp.statusCode == 200;
      if (up) {
        final body = await resp.transform(utf8.decoder).join();
        try {
          final j = jsonDecode(body) as Map<String, dynamic>;
          final age = j['frame_age_s'];
          _cameraLive = j['device'] != null && age is num && age < 2;
          _bridgeError = j['bridge_error']?.toString();
          if (j['rotate_180'] is bool && j['rotate_180'] != _rotate180) {
            _pushRotate();
          }
        } catch (_) {
          _cameraLive = false;
        }
      } else {
        await resp.drain<void>();
      }
    } catch (_) {
      up = false;
    } finally {
      client.close(force: true);
    }
    if (!mounted) return;
    if (mounted) setState(() => _bridgeUp = up);
    if (!up) _maybeSpawn();
  }

  String? _bridgeScript() {
    final env = Platform.environment['OUTRIDE_OAK_BRIDGE'];
    final candidates = <String>[
      if (env != null && env.isNotEmpty) env,
      r'C:\OutrideTest\app\tools\oak_usb_bridge\oak_bridge.py',
    ];
    // Beside the installed app: exe in build\windows\x64\runner\Release
    try {
      var dir = File(Platform.resolvedExecutable).parent;
      for (var i = 0; i < 6; i++) {
        candidates.add('${dir.path}${Platform.pathSeparator}tools'
            '${Platform.pathSeparator}oak_usb_bridge'
            '${Platform.pathSeparator}oak_bridge.py');
        dir = dir.parent;
      }
    } catch (_) {}
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  Future<void> _maybeSpawn() async {
    if (_spawning || !Platform.isWindows) return;
    if (_lastSpawn != null &&
        DateTime.now().difference(_lastSpawn!) < const Duration(seconds: 30)) {
      return;
    }
    final script = _bridgeScript();
    if (script == null) return;
    _spawning = true;
    _lastSpawn = DateTime.now();
    try {
      await Process.start(
        'python',
        [
          script,
          '--instance',
          'usb-1',
          '--zone',
          'camera',
          '--status-port',
          '$oakBridgeStatusPort',
          _rotate180 ? '--rotate-180' : '--no-rotate-180'
        ],
        mode: ProcessStartMode.detached,
      );
    } catch (_) {
      // python absent: tile keeps honest waiting state
    } finally {
      _spawning = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          color: Colors.black,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_bridgeUp && _cameraLive)
                const Expanded(
                    child: _OakSnapshot(
                        ip: '127.0.0.1', port: oakBridgeStatusPort))
              else
                Text(
                  _bridgeUp
                      ? 'OAK-D Pro (USB): bridge up, waiting for '
                          'camera frames… plug the camera in.'
                          '${_bridgeError == null ? '' : ' ($_bridgeError)'}'
                      : 'OAK-D Pro (USB): waiting for DepthAI bridge… '
                          'plug the camera in; it connects automatically.',
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              const SizedBox(height: 8),
              Text(
                'OAK-D Pro · USB DepthAI · '
                '${_cameraLive ? 'LIVE' : _bridgeUp ? 'BRIDGE UP, NO CAMERA' : 'CONNECTING…'} · '
                'detection + depth, corroboration only',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _toggleRotate,
                  child: Text('ROTATE 180: ${_rotate180 ? 'ON' : 'OFF'}'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// PiCam RTSP tile (MediaMTX on the Pi, 8554). media_kit/
/// libmpv decodes; health + fps are measured (playhead
/// advance + mpv estimated-vf-fps), never assumed. At most
/// 2 RTSP players decode at once app-wide — same Intel-
/// driver crash lesson as _DecodeGate (418241a); extra
/// discovered cameras wait honestly instead of churning
/// GPU textures. mpv cache/framedrop set so a slow tile
/// drops frames, never queues latency.
class _PiCamRtspTile extends StatefulWidget {
  const _PiCamRtspTile({required this.url});
  final String url;
  @override
  State<_PiCamRtspTile> createState() => _PiCamRtspTileState();
}

class _PiCamRtspTileState extends State<_PiCamRtspTile> {
  static int _players = 0;
  Player? _player;
  VideoController? _controller;
  Timer? _tick;
  final _health = DroneStreamHealthTracker();
  final _retry = DroneStreamRetryPolicy();
  DroneStreamHealth _healthNow = DroneStreamHealth.noSignal;
  bool _error = false;
  bool _waitingForSlot = false;
  double? _fps;
  Duration _position = Duration.zero;
  bool _playing = false;
  final List<StreamSubscription<dynamic>> _subs = [];

  @override
  void initState() {
    super.initState();
    _tryStart();
    _tick = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_player == null) {
        _tryStart();
      } else {
        unawaited(_poll());
      }
    });
  }

  void _tryStart() {
    if (_player != null || !mounted) return;
    if (_players >= 2) {
      if (!_waitingForSlot) setState(() => _waitingForSlot = true);
      return;
    }
    _waitingForSlot = false;
    _players++;
    final player = Player();
    _player = player;
    _controller = VideoController(player);
    _subs.add(player.stream.position.listen((v) => _position = v));
    _subs.add(player.stream.playing.listen((v) => _playing = v));
    _subs.add(player.stream.error.listen((_) => _error = true));
    _open();
  }

  void _open() {
    final player = _player;
    if (player == null) return;
    _error = false;
    _retry.clear();
    _health.beginOpen(DateTime.now());
    unawaited(() async {
      try {
        final platform = player.platform as dynamic;
        // Drop, never queue: no cache build-up, drop frames
        // at the video output when behind.
        await platform.setProperty('cache', 'no');
        await platform.setProperty('framedrop', 'vo');
        await platform.setProperty('rtsp-transport', 'tcp');
      } catch (_) {
        // property unsupported on this build: defaults stand
      }
      try {
        await player.open(Media(widget.url), play: true);
      } catch (_) {
        _error = true;
      }
    }());
  }

  @override
  void didUpdateWidget(_PiCamRtspTile old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url && _player != null) _open();
  }

  Future<void> _poll() async {
    final player = _player;
    if (player == null || !mounted) return;
    final now = DateTime.now();
    if (_error) {
      _health.markError();
      _retry.noteError(now);
      if (_retry.due(now)) {
        _retry.noteAttempt(now);
        _open();
        return;
      }
    } else {
      _retry.clear();
    }
    try {
      final raw = await (player.platform as dynamic)
          .getProperty('estimated-vf-fps') as String?;
      _fps = parseMpvFps(raw);
    } catch (_) {
      _fps = null; // unmeasurable here: show no fps, never fake
    }
    final h = _health.snapshot(
        isOpen: true, playing: _playing, position: _position, at: now);
    if (mounted) setState(() => _healthNow = h); // fps label refresh
  }

  @override
  void dispose() {
    _tick?.cancel();
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    if (_player != null) {
      _players--;
      _player!.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_waitingForSlot || _controller == null) {
      return const Text(
        'PiCam found — waiting for a decode slot '
        '(2 network tiles max, crash guard)…',
        style: TextStyle(color: Colors.white70, fontSize: 13),
      );
    }
    return Stack(
      children: [
        SizedBox.expand(
          child: Video(
              controller: _controller!,
              controls: NoVideoControls,
              fit: BoxFit.cover),
        ),
        Positioned(
          right: 6,
          top: 6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            color: Colors.black54,
            child: Text(
              '${_healthNow.label}'
              '${_fps == null ? '' : ' · ${_fps!.toStringAsFixed(0)} fps'}',
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
        ),
      ],
    );
  }
}
