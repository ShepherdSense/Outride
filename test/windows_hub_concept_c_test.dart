import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/theme.dart';
import 'package:outride/utils/shell_layout.dart';

void main() {
  test('Concept C hub is Windows wide only; Android unchanged', () {
    expect(outrideWindowsHub(width: 1400, platform: TargetPlatform.windows),
        isTrue);
    expect(outrideWindowsHub(width: 800, platform: TargetPlatform.windows),
        isFalse);
    expect(outrideWindowsHub(width: 1000, platform: TargetPlatform.windows),
        isFalse);
    expect(outrideWindowsHub(width: 1400, platform: TargetPlatform.android),
        isFalse);
    expect(outrideShellFor(width: 1400, platform: TargetPlatform.android),
        OutrideShell.bottomNav);
  });

  test('Windows Obsidian purple/charcoal, no amber; Android unchanged', () {
    final win = buildDarkTheme(windowsHub: true);
    final android = buildDarkTheme();
    expect(win.bottomNavigationBarTheme.selectedItemColor,
        OutrideColors.obsidianAccent);
    expect(win.colorScheme.secondary, OutrideColors.obsidianAccent);
    expect(win.scaffoldBackgroundColor, OutrideColors.obsidianBg);
    expect(win.colorScheme.secondary, isNot(OutrideColors.amber));
    expect(android.bottomNavigationBarTheme.selectedItemColor,
        OutrideColors.accent); // default theme unchanged; Android uses androidMission
    expect(android.colorScheme.secondary, OutrideColors.amber);
  });

  test('START auto-hides chrome into immersive map; pin restores', () {
    expect(
        outrideImmersiveMap(
            windowsHub: true, home: true, polling: true, chromePinned: false),
        isTrue);
    expect(
        outrideImmersiveMap(
            windowsHub: true, home: true, polling: false, chromePinned: false),
        isFalse);
    expect(
        outrideImmersiveMap(
            windowsHub: true, home: true, polling: true, chromePinned: true),
        isFalse);
    expect(
        outrideImmersiveMap(
            windowsHub: false, home: true, polling: true, chromePinned: false),
        isFalse);
    expect(
        outrideImmersiveMap(
            windowsHub: true, home: false, polling: true, chromePinned: false),
        isFalse);
  });
}
