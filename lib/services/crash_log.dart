import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Crash capture + heartbeat for silent native exits (MapLibre/Vulkan
/// teardown killed the process Dec 18 with no WER dump). Dart errors land
/// in the log; a stale heartbeat with no clean-exit marker is the evidence
/// trail for a native death, and tools/outride-watchdog.ps1 acts on it.
class CrashLog {
  CrashLog._();
  static final CrashLog instance = CrashLog._();

  Directory? _dir;
  DateTime? _lastErrorLog;

  /// Test seam: point logs at a temp dir.
  set dirOverride(Directory d) => _dir = d;
  Timer? _heartbeat;
  bool _installed = false;

  Directory get dir {
    if (_dir != null) return _dir!;
    String base;
    if (Platform.isWindows) {
      base = Platform.environment['LOCALAPPDATA'] ??
          Directory.systemTemp.path;
      _dir = Directory('$base\\Outride\\logs');
    } else {
      _dir = Directory('${Directory.systemTemp.path}/outride-logs');
    }
    try {
      _dir!.createSync(recursive: true);
    } catch (_) {}
    return _dir!;
  }

  File get logFile => File('${dir.path}${Platform.pathSeparator}outride.log');
  File get heartbeatFile =>
      File('${dir.path}${Platform.pathSeparator}heartbeat.txt');
  File get cleanExitFile =>
      File('${dir.path}${Platform.pathSeparator}clean-exit.txt');

  void log(String msg) {
    if (kIsWeb) return;
    try {
      if (logFile.existsSync() && logFile.lengthSync() > 5 * 1024 * 1024) {
        final old = File('${logFile.path}.1');
        if (old.existsSync()) old.deleteSync();
        logFile.renameSync(old.path);
      }
      logFile.writeAsStringSync(
        '${DateTime.now().toIso8601String()} pid=$pid $msg\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }

  void _beat() {
    try {
      heartbeatFile.writeAsStringSync(
        '${DateTime.now().toIso8601String()} pid=$pid '
        'rssMB=${(ProcessInfo.currentRss / 1048576).toStringAsFixed(0)}\n',
        flush: true,
      );
    } catch (_) {}
  }

  /// Call once from main() before runApp, inside runZonedGuarded.
  void install() {
    if (kIsWeb) return; // dart:io unavailable; sim has no log file
    if (_installed) return;
    _installed = true;
    final prevClean = cleanExitFile.existsSync();
    log('START cleanPrevExit=$prevClean');
    try {
      if (cleanExitFile.existsSync()) cleanExitFile.deleteSync();
    } catch (_) {}
    final prevFlutter = FlutterError.onError;
    FlutterError.onError = (details) {
      if (_rateOk()) {
        log('FLUTTER_ERROR ${details.exceptionAsString()}\n${details.stack}');
      }
      prevFlutter?.call(details);
    };
    ui.PlatformDispatcher.instance.onError = (error, stack) {
      if (_rateOk()) log('PLATFORM_ERROR $error\n$stack');
      return true;
    };
    _beat();
    _heartbeat = Timer.periodic(const Duration(seconds: 5), (_) => _beat());
  }

  bool _rateOk() {
    final now = DateTime.now();
    if (_lastErrorLog != null &&
        now.difference(_lastErrorLog!).inSeconds < 5) {
      return false;
    }
    _lastErrorLog = now;
    return true;
  }

  void stop() {
    _heartbeat?.cancel();
    _heartbeat = null;
    _installed = false;
  }

  void markCleanExit() {
    stop();
    try {
      cleanExitFile.writeAsStringSync(
          '${DateTime.now().toIso8601String()} pid=$pid\n',
          flush: true);
    } catch (_) {}
    log('CLEAN_EXIT');
  }
}
