/// Producer side of the EUD camera sensor (Dec 15 2026):
/// explicit operator enable/disable of the Android CameraX
/// foreground service ([EudCameraService] via the
/// `outride/eud_camera` method channel). EXPERIMENTAL,
/// UNVERIFIED on a real EUD.
///
/// Rules that are not negotiable here:
/// * Default OFF, never auto-started on launch/boot/restored
///   preference. Two activation paths, both operator-chosen
///   with the app open (the only legal camera-FGS start on
///   Android 14+): tap Enable, OR explicitly arm flip-up
///   auto-start (Dec 15) — camera permission is requested at
///   arm time, the flip detector then starts/stops the camera
///   on stowed->raised / raised->stowed transitions.
/// * Manual OFF always wins: tapping Disable latches auto
///   start off until the operator re-arms it. An operator-
///   started camera is never auto-stopped by stowing.
/// * The persistent notification + system privacy indicator
///   are part of the feature, not a bug to hide.
/// * Non-Android platforms report unavailable honestly; the
///   hub side (tiles/discovery) works everywhere.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'eud_flip_activation.dart';

enum EudProducerState { unavailable, off, starting, running, error }

/// Operator camera mode (Dec 15): ON = manual start now,
/// AUTO = flip-up activation, OFF = off and wins over both.
/// Choice persists across restarts; a persisted ON never
/// auto-starts the camera on launch (Android camera-FGS +
/// explicit-start rule) — it restores selected, tap starts.
/// Persisted AUTO re-arms only if camera permission is
/// already granted (no surprise prompt).
enum EudCameraMode { on, auto, off }

class EudCameraController extends ChangeNotifier {
  EudCameraController({
    MethodChannel? channel,
    bool? isAndroid,
    Stream<AccelerometerEvent>? accelStream,
    FlipUpDetector? flipDetector,
  })  : _channel = channel ?? const MethodChannel('outride/eud_camera'),
        _isAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid),
        _accelStream = accelStream,
        _flip = flipDetector ?? FlipUpDetector();

  final Stream<AccelerometerEvent>? _accelStream;
  final FlipUpDetector _flip;
  StreamSubscription<AccelerometerEvent>? _accelSub;
  bool _flipArmed = false;
  bool _manualOffLatch = false;
  bool _autoStarted = false;
  int _generation = 0;
  double? _armHeadingDeg;
  String? _armHubIp;

  /// Flip-up auto-start armed by the operator (this run only,
  /// never persisted/restored).
  bool get flipArmed => _flipArmed;
  EudCameraMode _mode = EudCameraMode.off;
  EudCameraMode get mode => _mode;

  static const _modeKey = 'eud_camera_mode';

  Future<void> _persistMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_modeKey, _mode.name);
    } catch (_) {}
  }

  /// Restore persisted mode at tile init. Never starts the
  /// camera by itself (see enum doc).
  Future<void> restoreMode({double? headingDeg, String? hubIp}) async {
    final gen = _generation;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_modeKey);
      _mode = EudCameraMode.values.firstWhere((m) => m.name == saved,
          orElse: () => EudCameraMode.off);
    } catch (_) {
      _mode = EudCameraMode.off;
    }
    if (gen != _generation) return; // operator tapped first
    if (_mode == EudCameraMode.auto && _isAndroid) {
      final cam = await Permission.camera.status;
      if (cam.isGranted) {
        await armFlipActivation(headingDeg: headingDeg, hubIp: hubIp);
      } else {
        _set(_state,
            'Flip-up AUTO restored but camera permission is not '
            'granted — tap AUTO to grant and arm.');
      }
    }
    notifyListeners();
  }

  /// Single mode selector entry point (ON / AUTO / OFF).
  Future<void> setMode(EudCameraMode mode,
      {double? headingDeg, String? hubIp}) async {
    final gen = ++_generation; // OFF during an await wins
    _mode = mode;
    await _persistMode();
    switch (mode) {
      case EudCameraMode.on:
        disarmFlipActivation();
        _manualOffLatch = false;
        await enable(headingDeg: headingDeg, hubIp: hubIp);
        if (gen != _generation && _mode == EudCameraMode.off) {
          await _stopService();
        }
      case EudCameraMode.auto:
        await armFlipActivation(headingDeg: headingDeg, hubIp: hubIp);
        if (gen != _generation) {
          disarmFlipActivation();
          return;
        }
        if (!_flipArmed) {
          _mode = EudCameraMode.off;
          await _persistMode();
        }
      case EudCameraMode.off:
        disarmFlipActivation();
        await disable(); // off wins, latch set
    }
    notifyListeners();
  }

  /// True when the running camera was auto-started by a flip
  /// (drives the in-app CAMERA LIVE banner + auto-stop).
  bool get autoStarted => _autoStarted && running;

  final MethodChannel _channel;
  final bool _isAndroid;

  EudProducerState _state = EudProducerState.off;
  String _statusLine = 'EUD camera off. Enable it to turn this '
      'phone into a camera sensor for the hub.';
  String? _streamUrl;
  int? _batteryPct;
  String? _thermal;
  double _zoomRatio = 1, _minZoom = 1, _maxZoom = 1;
  bool _autoZoom = true;
  String _lensInfo = 'unknown';

  bool get isAndroid => _isAndroid;
  EudProducerState get state => _state;
  bool get running => _state == EudProducerState.running;
  String get statusLine => _statusLine;
  String? get streamUrl => _streamUrl;
  int? get batteryPct => _batteryPct;
  String? get thermal => _thermal;
  double get zoomRatio => _zoomRatio;
  double get minZoomRatio => _minZoom;
  double get maxZoomRatio => _maxZoom;
  bool get autoZoom => _autoZoom;
  String get lensInfo => _lensInfo;

  /// Operator zoom (wide/ultrawide/tele/digital as the phone
  /// reports it). Manual zoom overrides auto-zoom until
  /// auto is re-enabled. Ratio is clamped natively to the
  /// phone-reported range + thermal/battery guard; beyond
  /// the telephoto optical step it is digital zoom and the
  /// status line says the reported max — never assume 100x
  /// until this device reports it.
  Future<void> setZoom(double ratio) async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('setZoom', {'zoomRatio': ratio});
    } catch (_) {}
    await refreshStatus();
  }

  Future<void> setAutoZoom(bool on) async {
    _autoZoom = on;
    notifyListeners();
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('setZoom', {'autoZoom': on});
    } catch (_) {}
    await refreshStatus();
  }

  void _set(EudProducerState state, String line) {
    _state = state;
    _statusLine = line;
    notifyListeners();
  }

  /// Explicit operator enable. [headingDeg] is the operator-
  /// declared compass direction the camera faces (null =
  /// unknown; bearings then stay relative, never claimed
  /// compass). [hubIp] optionally unicasts sightings/announces
  /// to the hub in addition to LAN broadcast.
  Future<bool> enable({double? headingDeg, String? hubIp}) =>
      _enable(headingDeg: headingDeg, hubIp: hubIp, auto: false);

  Future<bool> _enable(
      {double? headingDeg, String? hubIp, required bool auto}) async {
    if (!_isAndroid) {
      _set(
          EudProducerState.unavailable,
          'EUD camera producer is Android-only. This device can '
          'still receive EUD cameras as tiles.');
      return false;
    }
    _set(EudProducerState.starting, 'Starting EUD camera…');
    try {
      // Auto path never prompts: status check only.
      final cam = auto
          ? await Permission.camera.status
          : await Permission.camera.request();
      if (!cam.isGranted) {
        _set(
            EudProducerState.error,
            'Camera permission denied — EUD camera cannot start. '
            'Grant it in system settings, then enable again.');
        return false;
      }
      // Notification permission only controls visibility of the
      // persistent notification on Android 13+; denial does not
      // block the service, but the operator should know the
      // notification may be hidden (privacy indicator remains).
      final notif = auto
          ? await Permission.notification.status
          : await Permission.notification.request();
      final ok = await _channel.invokeMethod<bool>('start', {
        if (headingDeg != null) 'headingDeg': headingDeg % 360,
        if (hubIp != null && hubIp.trim().isNotEmpty) 'hubIp': hubIp.trim(),
      });
      if (ok != true) {
        _set(
            EudProducerState.error,
            'EUD camera service did not start. Keep the app open '
            'and the screen on, then try again.');
        return false;
      }
      _autoStarted = auto;
      _set(
          EudProducerState.running,
          '${auto ? 'CAMERA LIVE — auto-started by flip-up. ' : ''}'
          'EUD camera running — persistent notification + camera '
          'indicator stay on while it runs.'
          '${notif.isGranted ? '' : ' Notification permission '
              'denied: the notification may be hidden, the '
              'privacy indicator still shows.'}');
      await refreshStatus();
      return true;
    } on PlatformException catch (e) {
      _set(EudProducerState.error,
          'EUD camera failed to start: ${e.message ?? e.code}');
      return false;
    } catch (e) {
      _set(EudProducerState.error, 'EUD camera failed to start: $e');
      return false;
    }
  }

  /// Operator tap OFF. Manual off wins over flip-up: latches
  /// auto-start until re-armed, even if still armed on screen.
  Future<void> disable() async {
    _manualOffLatch = true;
    if (_mode != EudCameraMode.off) {
      _mode = EudCameraMode.off;
      unawaited(_persistMode());
    }
    _autoStarted = false;
    await _stopService();
  }

  Future<void> _stopService() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('stop');
    } catch (_) {
      // Stopping must never wedge the UI; status refresh below
      // reports the service's actual state.
    }
    _streamUrl = null;
    _set(
        EudProducerState.off,
        'EUD camera off. Enable it to turn this phone into a '
        'camera sensor for the hub.');
  }

  /// Explicitly arm flip-up auto-start. Requests camera
  /// permission NOW (explicit permission, app open) so a later
  /// flip never triggers a surprise prompt; denial = not armed.
  /// Arming clears the manual-off latch (operator re-chose).
  Future<bool> armFlipActivation(
      {double? headingDeg, String? hubIp}) async {
    if (!_isAndroid) {
      _set(EudProducerState.unavailable,
          'Flip-up camera activation is Android-only.');
      return false;
    }
    final gen = _generation;
    final cam = await Permission.camera.request();
    if (gen != _generation) return false; // OFF tapped meanwhile
    if (!cam.isGranted) {
      _set(EudProducerState.error,
          'Camera permission denied — flip-up auto-start not '
          'armed. Grant it in system settings, then arm again.');
      return false;
    }
    await Permission.notification.request();
    if (gen != _generation) return false;
    _manualOffLatch = false;
    _armHeadingDeg = headingDeg;
    _armHubIp = hubIp;
    _flip.reset();
    _flipArmed = true;
    _accelSub ??= (_accelStream ?? accelerometerEventStream()).listen(
      (e) => unawaited(onAccelSample(e.x, e.y, e.z, e.timestamp)),
      onError: (Object err) {
        _flipArmed = false;
        _accelSub = null;
        _set(_state,
            'Flip-up auto-start off — accelerometer unavailable '
            '($err). Tap Enable to start the camera manually.');
      },
      cancelOnError: true,
    );
    if (!running) {
      _set(_state,
          'AUTO armed — flip phone up to start camera, flip '
          'down to stop. OFF always wins.');
    } else {
      notifyListeners();
    }
    return true;
  }

  void disarmFlipActivation() {
    _flipArmed = false;
    unawaited(_accelSub?.cancel());
    _accelSub = null;
    _flip.reset();
    notifyListeners();
  }

  /// One accelerometer sample (test seam + stream handler).
  Future<void> onAccelSample(
      double x, double y, double z, DateTime at) async {
    if (!_flipArmed) return;
    final event = _flip.onSample(x, y, z, at);
    if (event == FlipEvent.flippedUp) {
      if (_manualOffLatch || running ||
          _state == EudProducerState.starting) {
        return; // manual off wins; never double-start
      }
      await _enable(
          headingDeg: _armHeadingDeg, hubIp: _armHubIp, auto: true);
    } else if (event == FlipEvent.stowed) {
      // Only an auto-started camera auto-stops on stow,
      // including one still starting.
      if ((_autoStarted || _state == EudProducerState.starting) &&
          (running || _state == EudProducerState.starting)) {
        _generation++;
        await _stopService();
      }
      _autoStarted = false;
    }
  }

  @override
  void dispose() {
    unawaited(_accelSub?.cancel());
    super.dispose();
  }

  /// Pull the service's own status (running, stream URL,
  /// battery, thermal, frame age). The service is the truth —
  /// Dart state alone must never claim "running".
  Future<void> refreshStatus() async {
    if (!_isAndroid) return;
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>('status');
      if (raw == null) return;
      final running = raw['running'] == true;
      _streamUrl = raw['streamUrl'] as String?;
      _batteryPct = (raw['batteryPct'] as num?)?.toInt();
      _thermal = raw['thermal'] as String?;
      _zoomRatio = (raw['zoomRatio'] as num?)?.toDouble() ?? _zoomRatio;
      _minZoom = (raw['minZoomRatio'] as num?)?.toDouble() ?? _minZoom;
      _maxZoom = (raw['maxZoomRatio'] as num?)?.toDouble() ?? _maxZoom;
      _autoZoom = raw['autoZoom'] as bool? ?? _autoZoom;
      _lensInfo = raw['lensInfo'] as String? ?? _lensInfo;
      if (running && _state != EudProducerState.running) {
        _set(
            EudProducerState.running,
            'EUD camera running — persistent notification + '
            'camera indicator stay on while it runs.');
      } else if (!running && _state == EudProducerState.running) {
        _set(
            EudProducerState.off,
            'EUD camera stopped (service no longer running — '
            'Android or battery policy may have ended it).');
      } else {
        notifyListeners();
      }
    } catch (_) {
      // Status is best-effort; enable/disable surface errors.
    }
  }
}
