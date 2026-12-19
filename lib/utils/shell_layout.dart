/// Shell layout split (Jeremy, Dec 15, 2026): Windows hub = wide
/// multi-panel with a side rail; Android EUD = touch-first bottom
/// nav, single column. Same core, same screens — only the shell
/// and panel arrangement differ. Android stays bottom-nav even on
/// a wide tablet: it is a touch EUD, not a hub.
library;

import 'package:flutter/foundation.dart';

enum OutrideShell { bottomNav, rail }

/// Web sim platform: default Windows hub; ?sim=android = Android mission.
String? get _webSim => kIsWeb ? Uri.base.queryParameters['sim'] : null;

bool outrideIsWindows([TargetPlatform? platform]) {
  if (kIsWeb) return _webSim != 'android';
  return (platform ?? defaultTargetPlatform) == TargetPlatform.windows;
}

/// Obsidian Windows hub (ribbon+sidebar needs room): Windows + wide only. Android unchanged.
bool outrideWindowsHub({required double width, TargetPlatform? platform}) =>
    outrideIsWindows(platform) && width >= 1100;

bool outrideIsAndroid([TargetPlatform? platform]) {
  if (kIsWeb) return _webSim == 'android';
  return (platform ?? defaultTargetPlatform) == TargetPlatform.android;
}

bool outrideIsDesktop([TargetPlatform? platform]) {
  if (kIsWeb) return _webSim != 'android';
  final p = platform ?? defaultTargetPlatform;
  return p == TargetPlatform.windows ||
      p == TargetPlatform.linux ||
      p == TargetPlatform.macOS;
}

/// Rail only on a desktop hub with room for it; everything else
/// (Android EUD, narrow desktop window) keeps the bottom nav.
OutrideShell outrideShellFor(
    {required double width, TargetPlatform? platform}) {
  if (outrideIsDesktop(platform) && width >= 900) {
    return OutrideShell.rail;
  }
  return OutrideShell.bottomNav;
}

/// Multi-panel arrangement inside a screen (e.g. Fetch radar beside
/// its panels) — same desktop+wide gate as the rail.
bool outrideWidePanels({required double width, TargetPlatform? platform}) =>
    outrideShellFor(width: width, platform: platform) == OutrideShell.rail;

/// Immersive Windows map (Jeremy Dec 17): START on Home auto-hides
/// sidebar/tabs/status; manual pin brings chrome back. Windows only.
bool outrideImmersiveMap(
        {required bool windowsHub,
        required bool home,
        required bool polling,
        required bool chromePinned}) =>
    windowsHub && home && polling && !chromePinned;
