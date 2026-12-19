/// EUD camera tiles for universal cameras (Dec 15 2026).
/// EXPERIMENTAL, UNVERIFIED on a real EUD.
///
/// Two tiles, one file so camera_feed_screen.dart needs only a
/// minimal hook (the PiCam work owns that screen):
/// * [EudCameraControlTile] — Android only: explicit operator
///   enable/disable of this phone as a camera sensor, with the
///   honest Android constraints on screen before enabling.
/// * [EudCameraTile] — hub side: auto-connected MJPEG tile for
///   an announced EUD camera, gone-quiet shown honestly.
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/chat_vision.dart' show visionAgeString;
import '../services/eud_camera_controller.dart';
import '../services/eud_camera_protocol.dart';
import '../theme.dart';

/// Explicit-enable control. Renders nothing on non-Android
/// (the producer is Android-only; hub tiles still show).
class EudCameraControlTile extends StatefulWidget {
  const EudCameraControlTile({super.key, this.controller});

  /// Test seam.
  final EudCameraController? controller;

  @override
  State<EudCameraControlTile> createState() => _EudCameraControlTileState();
}

class _EudCameraControlTileState extends State<EudCameraControlTile> {
  late final EudCameraController _controller =
      widget.controller ?? EudCameraController();
  final _heading = TextEditingController();
  final _hubIp = TextEditingController();
  bool _showConstraints = false;
  Timer? _statusTimer;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    if (_controller.isAndroid) {
      unawaited(_controller.refreshStatus());
      unawaited(_controller.restoreMode());
      _statusTimer = Timer.periodic(const Duration(seconds: 10),
          (_) => unawaited(_controller.refreshStatus()));
    }
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    _controller.removeListener(_onChanged);
    if (widget.controller == null) {
      _controller.disarmFlipActivation();
      _controller.dispose();
    }
    _heading.dispose();
    _hubIp.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }


  @override
  Widget build(BuildContext context) {
    if (!_controller.isAndroid) return const SizedBox.shrink();
    final running = _controller.running;
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          color: OutrideColors.surface,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.phone_android,
                      color:
                          running ? OutrideColors.green : OutrideColors.muted,
                      size: 20),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'This phone as a camera sensor (EUD) — '
                      'experimental, unverified on a real EUD',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              if (_controller.running)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 6),
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    color: const Color(0xFF7F1D1D),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(children: [
                    const Icon(Icons.circle,
                        color: Color(0xFFF87171), size: 10),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _controller.autoStarted
                            ? 'CAMERA LIVE — auto-started by '
                                'flip-up. Flip down or tap off '
                                'to stop.'
                            : 'CAMERA LIVE — started by '
                                'operator. Tap off to stop.',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w700),
                      ),
                    ),
                  ]),
                ),
              Text(_controller.statusLine,
                  style: const TextStyle(
                      color: OutrideColors.muted, fontSize: 12)),
              const SizedBox(height: 8),
              Row(children: [
                for (final (mode, label, icon) in [
                  (EudCameraMode.on, 'ON', Icons.videocam),
                  (EudCameraMode.auto, 'AUTO', Icons.flip),
                  (EudCameraMode.off, 'OFF', Icons.videocam_off),
                ])
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: FilledButton.icon(
                        icon: Icon(icon, size: 16),
                        label: Text(label),
                        style: FilledButton.styleFrom(
                          backgroundColor: _controller.mode == mode
                              ? OutrideColors.accent
                              : OutrideColors.surface,
                          foregroundColor: _controller.mode == mode
                              ? Colors.black
                              : Colors.white,
                        ),
                        onPressed: _controller.state ==
                                EudProducerState.starting
                            ? null
                            : () {
                                final heading =
                                    double.tryParse(_heading.text.trim());
                                unawaited(_controller.setMode(mode,
                                    headingDeg: heading != null &&
                                            heading.isFinite
                                        ? heading
                                        : null,
                                    hubIp: _hubIp.text));
                              },
                      ),
                    ),
                  ),
              ]),
              const Text(
                'ON starts now · AUTO starts on flip-up, stops '
                'on flip-down · OFF always wins. Choice saved.',
                style:
                    TextStyle(color: OutrideColors.muted, fontSize: 11),
              ),
              if (_controller.streamUrl != null)
                Text('Stream: ${_controller.streamUrl}',
                    style: const TextStyle(
                        color: OutrideColors.muted, fontSize: 12)),
              if (!running) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _heading,
                        keyboardType: TextInputType.number,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: const InputDecoration(
                          labelText: 'Camera faces (° compass, optional)',
                          labelStyle: TextStyle(
                              color: OutrideColors.muted, fontSize: 12),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: _hubIp,
                        keyboardType: TextInputType.url,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: const InputDecoration(
                          labelText: 'Hub IP (optional, else broadcast)',
                          labelStyle: TextStyle(
                              color: OutrideColors.muted, fontSize: 12),
                          isDense: true,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              if (running) ...[
                const SizedBox(height: 8),
                Text(
                  'Lens ${_controller.lensInfo} · zoom '
                  '${_controller.zoomRatio.toStringAsFixed(1)}x '
                  '(phone reports '
                  '${_controller.minZoomRatio.toStringAsFixed(1)}–'
                  '${_controller.maxZoomRatio.toStringAsFixed(0)}x; '
                  'beyond telephoto optical = digital)',
                  style: const TextStyle(
                      color: OutrideColors.muted, fontSize: 12),
                ),
                Wrap(spacing: 6, children: [
                  for (final (label, ratio) in [
                    ('Wide', _controller.minZoomRatio),
                    ('1x', 1.0),
                    ('3x', 3.0),
                    ('5x', 5.0),
                    ('Max', _controller.maxZoomRatio),
                  ])
                    ChoiceChip(
                      label: Text(label),
                      selected: (_controller.zoomRatio - ratio).abs() < 0.05,
                      onSelected: (_) =>
                          unawaited(_controller.setZoom(ratio)),
                    ),
                ]),
                Row(children: [
                  const Expanded(
                    child: Text(
                      'Auto zoom-in on detected object, then '
                      'back wide (manual zoom overrides)',
                      style:
                          TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                  Switch(
                    value: _controller.autoZoom,
                    activeThumbColor: OutrideColors.accent,
                    onChanged: (v) =>
                        unawaited(_controller.setAutoZoom(v)),
                  ),
                ]),
              ],
              TextButton(
                onPressed: () =>
                    setState(() => _showConstraints = !_showConstraints),
                child: Text(
                  _showConstraints
                      ? 'Hide limits'
                      : 'Limits: screen-off, folded, battery, privacy',
                  style: const TextStyle(
                      color: OutrideColors.accent, fontSize: 12),
                ),
              ),
              if (_showConstraints)
                for (final line in eudConstraintLines)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text('• $line',
                        style: const TextStyle(
                            color: OutrideColors.muted, fontSize: 12)),
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Hub-side tile for one announced EUD camera. MJPEG frames
/// decoded drop-never-queue with a hard buffer cap (same
/// discipline as the OAK tile); stale devices say gone-quiet
/// instead of showing a frozen frame as live.
class EudCameraTile extends StatefulWidget {
  const EudCameraTile({super.key, required this.device});

  final EudCameraDevice device;

  @override
  State<EudCameraTile> createState() => _EudCameraTileState();
}

class _EudCameraTileState extends State<EudCameraTile> {
  ui.Image? _image;
  HttpClient? _client;
  StreamSubscription<List<int>>? _sub;
  bool _decoding = false;
  bool _failed = false;
  DateTime? _lastFrameAt;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    _connect();
  }

  @override
  void didUpdateWidget(EudCameraTile old) {
    super.didUpdateWidget(old);
    if (old.device.streamUrl != widget.device.streamUrl) {
      _teardownStream();
      _connect();
    }
  }

  @override
  void dispose() {
    _teardownStream();
    _image?.dispose();
    super.dispose();
  }

  void _teardownStream() {
    _retryTimer?.cancel();
    _retryTimer = null;
    unawaited(_sub?.cancel());
    _sub = null;
    _client?.close(force: true);
    _client = null;
  }

  Future<void> _connect() async {
    final url = widget.device.streamUrl;
    if (url == null || widget.device.isStale) return;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    _client = client;
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) {
        throw StateError('stream ${resp.statusCode}');
      }
      final buf = <int>[];
      _sub = resp.listen((chunk) {
        buf.addAll(chunk);
        if (buf.length > 524288) {
          final soi = _find(buf, 0xD8, buf.length - 262144);
          buf.removeRange(0, soi > 0 ? soi : buf.length);
        }
        Uint8List? newest;
        while (true) {
          final soi = _find(buf, 0xD8);
          if (soi < 0) {
            if (buf.length > 65536) buf.clear();
            break;
          }
          final eoi = _find(buf, 0xD9, soi + 2);
          if (eoi < 0) {
            if (soi > 0) buf.removeRange(0, soi);
            break;
          }
          if (!_decoding) {
            newest = Uint8List.fromList(buf.sublist(soi, eoi + 2));
          }
          buf.removeRange(0, eoi + 2);
        }
        if (newest != null) unawaited(_decode(newest));
      }, onError: (_) => _retry(), onDone: _retry);
    } catch (_) {
      _retry();
    }
  }

  int _find(List<int> buf, int second, [int from = 0]) {
    for (var i = from; i + 1 < buf.length; i++) {
      if (buf[i] == 0xFF && buf[i + 1] == second) return i;
    }
    return -1;
  }

  void _retry() {
    if (!mounted) return;
    setState(() => _failed = _image == null);
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !widget.device.isStale) {
        _teardownStream();
        unawaited(_connect());
      }
    });
  }

  Future<void> _decode(Uint8List jpg) async {
    if (_decoding) return; // drop, never queue
    _decoding = true;
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(jpg, targetWidth: 854);
      final info = await codec.getNextFrame();
      final image = info.image;
      if (!mounted) {
        image.dispose();
        return;
      }
      final old = _image;
      setState(() {
        _image = image;
        _failed = false;
        _lastFrameAt = DateTime.now();
      });
      if (old != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
    } catch (_) {
      // One bad JPEG never wedges the tile.
    } finally {
      codec?.dispose();
      _decoding = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final device = widget.device;
    final stale = device.isStale;
    final frameAge =
        _lastFrameAt == null ? null : DateTime.now().difference(_lastFrameAt!);
    final live =
        !stale && frameAge != null && frameAge < const Duration(seconds: 3);
    return Padding(
      key: ValueKey(device.feedId),
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          color: Colors.black,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_image != null && !stale)
                Expanded(child: RawImage(image: _image, width: double.infinity, height: double.infinity, fit: BoxFit.cover))
              else
                Text(
                  stale
                      ? 'EUD camera gone quiet — last announce '
                          '${visionAgeString(DateTime.now().difference(device.lastAnnounceAt))}. '
                          'Screen-off/folded operation is best-effort; '
                          'Android may have stopped it.'
                      : device.streamUrl == null
                          ? 'EUD camera announced with no stream '
                              'address (no LAN IP yet). Sightings '
                              'still arrive on UDP 49160.'
                          : _failed
                              ? 'EUD stream unreachable — retrying. '
                                  'Check both devices are on the '
                                  'same network.'
                              : 'Connecting to EUD stream…',
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              const SizedBox(height: 8),
              Text(
                '${device.name} · EUD · '
                '${live ? 'LIVE' : stale ? 'GONE QUIET' : 'CONNECTING…'} · '
                '${device.statusLine} · coarse classes + motion, '
                'corroboration only',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
