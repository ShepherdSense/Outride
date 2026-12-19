import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'screens/systems_screen.dart';
import 'screens/fetch_screen.dart';
import 'screens/picture_screen.dart';
import 'screens/sensors_screen.dart';
import 'screens/settings.dart';
import 'services/crash_log.dart';
import 'services/experimental_sensors.dart';
import 'services/sensor_toggles.dart';
import 'state/app_state.dart';
import 'theme.dart';
import 'utils/shell_layout.dart';
import 'widgets/app_top_bar.dart';
import 'widgets/outride_motion.dart';

void main() {
  runZonedGuarded(() {
    WidgetsFlutterBinding.ensureInitialized();
    CrashLog.instance.install();
  // Drone tab video (media_kit/libmpv). Required before any Player
  // is constructed; a no-op cost when the tab is never opened.
  if (!kIsWeb) MediaKit.ensureInitialized();
  // Experimental-sensors list filter (Settings switch): load the
  // persisted choice before the first frame so the Sensors list
  // starts in the right state, never flashing in.
  unawaited(experimentalSensors.load());
  unawaited(sensorToggles.load());
    runApp(const OutrideApp());
  }, (error, stack) {
    CrashLog.instance.log('ZONE_ERROR $error\n$stack');
  });
}

/// Outride — dark-mode-only companion app for a Silvus StreamCaster
/// mesh-radio tripwire.
class OutrideApp extends StatefulWidget {
  const OutrideApp({super.key});

  @override
  State<OutrideApp> createState() => _OutrideAppState();
}

/// Bottom destinations. Fetch is conditional: it only exists while
/// a ball is actually reporting (Jeremy, Dec 15, 2026 — the tab
/// opens when Outride recognises a connected Fetch, with the radar
/// screen inside). Identity is by enum, never by index, so the tab
/// appearing/leaving can never shift the operator onto the wrong
/// screen.
enum OutrideDest { home, systems, sensors, fetch, settings }

/// Destinations for the current connection state. Pure + tested:
/// no connected Fetch = no Fetch tab, ever.
List<OutrideDest> outrideDestinations({required bool fetchConnected}) => [
      OutrideDest.home,
      OutrideDest.systems,
      OutrideDest.sensors,
      if (fetchConnected) OutrideDest.fetch,
      OutrideDest.settings,
    ];

class _OutrideAppState extends State<OutrideApp> {
  final AppState _state = AppState();
  OutrideDest _dest = OutrideDest.home;

  // Nav chrome state only. The shell does NOT rebuild on every
  // AppState poll tick (4 Hz/driver): it rebuilds when Fetch
  // connection or the simulated flag actually flips.
  bool _fetchConnected = false;
  bool _simulated = false;
  bool _polling = false;
  bool _chromePinned = false;
  Timer? _expiryTimer;
  final GlobalKey _pageKey = GlobalKey();
  AppLifecycleListener? _lifecycle;

  void _onState() {
    final fc = _state.fetchDriver?.isConnectedAt(DateTime.now()) ?? false;
    final sim = _state.settings.simulatedMode;
    final polling = _state.polling;
    if (fc == _fetchConnected && sim == _simulated && polling == _polling) {
      return;
    }
    setState(() {
      _fetchConnected = fc;
      _simulated = sim;
      _polling = polling;
      if (!polling) _chromePinned = false; // next START auto-hides again
      // Ball went quiet on its own tab: reset for real, so a later
      // reconnect never yanks the operator back unprompted.
      if (!fc && _dest == OutrideDest.fetch) _dest = OutrideDest.home;
    });
  }

  @override
  void initState() {
    super.initState();
    // Home discovery starts with the app shell, not the AppState
    // constructor: the coordinator owns periodic timers, and
    // starting them in the constructor would leave pending timers
    // in widget tests that pump an AppState (flutter_test checks
    // timers before tearDowns run).
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        CrashLog.instance.markCleanExit();
        return ui.AppExitResponse.exit;
      },
      onStateChange: (state) {
        if (state == AppLifecycleState.detached) {
          CrashLog.instance.markCleanExit();
        }
      },
    );
    _state.startHomeDiscovery();
    _simulated = _state.settings.simulatedMode;
    _polling = _state.polling;
    _state.addListener(_onState);
    // Exact-ish tab expiry even between poll notifies.
    _expiryTimer =
        Timer.periodic(const Duration(seconds: 5), (_) => _onState());
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    _expiryTimer?.cancel();
    _state.removeListener(_onState);
    _state.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final windowsHub = outrideWindowsHub(width: width);
    final theme = buildDarkTheme(
        windowsHub: outrideIsWindows(), androidMission: outrideIsAndroid());
    return MaterialApp(
      title: 'Outride',
      theme: theme,
      darkTheme: theme,
      // Dark mode first, always: there is no light theme by design.
      themeMode: ThemeMode.dark,
      // Jeremy, Dec 18: sensor screens' bottom button sat 3/4
      // behind the Android navigation dock. Edge-to-edge lets
      // every route (tab bodies, pushed instruments, bottom
      // sheets) draw under the system nav bar, so inset the
      // whole Navigator once here: nothing interactive can
      // land under the dock on any screen. Top stays false —
      // AppBars and the Android home SafeArea own the status
      // bar. Windows insets are zero, so the hub is untouched.
      builder: (context, child) => ColoredBox(
        color: theme.scaffoldBackgroundColor,
        child: SafeArea(top: false, child: child ?? const SizedBox()),
      ),
      home: ListenableBuilder(
        listenable: _state,
        builder: (context, _) {
          // Fetch tab exists ONLY while a ball is reporting.
          final fetchConnected =
              _state.fetchDriver?.isConnectedAt(DateTime.now()) ?? false;
          final dests = outrideDestinations(fetchConnected: fetchConnected);
          // If the ball went quiet while its tab was open, fall
          // back Home — never strand the operator on a dead tab,
          // and never index-shift onto a different screen.
          final dest = dests.contains(_dest) ? _dest : OutrideDest.home;
          // Windows hub wide = side rail + multi-panel screens;
          // Android EUD = touch-first bottom nav. Same core.
          final shell = outrideShellFor(width: width);
          final immersive = outrideImmersiveMap(
              windowsHub: windowsHub,
              home: dest == OutrideDest.home,
              polling: _state.polling,
              chromePinned: _chromePinned);
          final page = AnimatedSwitcher(
            key: _pageKey,
            duration: OutrideMotion.standard,
            switchInCurve: OutrideMotion.curve,
            switchOutCurve: OutrideMotion.curve,
            transitionBuilder: OutrideMotion.fadeSlideTransition,
            child: switch (dest) {
              OutrideDest.home => PictureScreen(
                  key: const ValueKey('home'),
                  state: _state,
                  windowsImmersive: immersive),
              // Systems replaces the AI section (Jeremy, Dec 16):
              // devices/connections activated/deactivated here,
              // Home stays a clean map. The deterministic command
              // engine still runs in-app; it just has no nav tab.
              OutrideDest.systems =>
                SystemsScreen(key: const ValueKey('systems'), state: _state),
              OutrideDest.sensors =>
                SensorsScreen(key: const ValueKey('sensors'), state: _state),
              OutrideDest.fetch =>
                FetchScreen(key: const ValueKey('fetch'), state: _state),
              OutrideDest.settings =>
                SettingsScreen(key: const ValueKey('settings'), state: _state),
            },
          );
          if (windowsHub) {
            if (immersive) {
              return Scaffold(
                  body: Stack(children: [
                Positioned.fill(child: page),
                Positioned(left: 14, top: 14, child: _glassChromeButton()),
              ]));
            }
            return Scaffold(body: _obsidianShell(dests, dest, page));
          }
          return Scaffold(
            // Android (Jeremy, Dec 18): no top AppBar — it duplicated
            // the mission header's OUTRIDE title and LIVE pill. The
            // mission header is the one header; SafeArea below keeps
            // content clear of the status bar.
            appBar: outrideIsAndroid()
                ? null
                : AppBar(
                    title: AppTopBar(
                        simulated: _simulated, windowsHub: windowsHub),
                  ),
            body: SafeArea(
                top: outrideIsAndroid(),
                bottom: false,
                child: shell == OutrideShell.rail
                ? Row(children: [
                    NavigationRail(
                      selectedIndex: dests.indexOf(dest),
                      onDestinationSelected: (i) =>
                          setState(() => _dest = dests[i]),
                      labelType: NavigationRailLabelType.all,
                      scrollable: true,
                      destinations: [
                        for (final d in dests)
                          NavigationRailDestination(
                            icon: Icon(_destIcon(d)),
                            label: Text(_destLabel(d)),
                          ),
                      ],
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(child: page),
                  ])
                : page),
            bottomNavigationBar: shell == OutrideShell.rail
                ? null
                : BottomNavigationBar(
                    type: BottomNavigationBarType.fixed,
                    currentIndex: dests.indexOf(dest),
                    onTap: (i) => setState(() => _dest = dests[i]),
                    items: [
                      for (final d in dests)
                        BottomNavigationBarItem(
                            icon: Icon(outrideIsAndroid()
                                ? _androidDestIcon(d)
                                : _destIcon(d)),
                            label: outrideIsAndroid()
                                ? _androidDestLabel(d)
                                : _destLabel(d)),
                    ],
                  ),
          );
        },
      ),
    );
  }

  /// Obsidian-style Windows shell (Jeremy, Dec 17 2026): narrow
  /// icon ribbon only (big sidebar removed Dec 18), tab bar,
  /// thin status bar. Map-first Home is preserved inside the tab;
  /// Android never sees this shell.
  Widget _obsidianShell(
      List<OutrideDest> dests, OutrideDest dest, Widget page) {
    void go(OutrideDest d) => setState(() => _dest = d);
    return Row(children: [
      // Ribbon
      Container(
        width: 44,
        color: OutrideColors.obsidianRibbon,
        child: Column(children: [
          const SizedBox(height: 10),
          ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.asset('assets/icon/outride_mark_header.png',
                  width: 30, height: 30)),
          const SizedBox(height: 10),
          for (final d in dests.where((d) => d != OutrideDest.settings))
            _ribbonBtn(d, dest, go),
          const Spacer(),
          if (_state.polling && dest == OutrideDest.home && _chromePinned)
            Tooltip(
                message: 'Full-screen map',
                child: IconButton(
                    icon: const Icon(Icons.fullscreen,
                        size: 18, color: OutrideColors.obsidianAccent),
                    onPressed: () =>
                        setState(() => _chromePinned = false))),
          _ribbonBtn(OutrideDest.settings, dest, go),
          const SizedBox(height: 10),
        ]),
      ),
      // Workspace: tabs + page + status bar
      Expanded(
        child: Column(children: [
          Expanded(
              child: ColoredBox(color: OutrideColors.obsidianBg, child: page)),
          Container(
            height: 26,
            color: const Color(0xFF8A8F94).withValues(alpha: 0.14),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(children: [
              const Icon(Icons.shield_outlined,
                  size: 13, color: OutrideColors.obsidianAccent),
              const SizedBox(width: 6),
              Text('${_destLabel(dest)} · defensive only · object-class only',
                  style: const TextStyle(
                      fontSize: 11, color: OutrideColors.obsidianMuted)),
              const Spacer(),
              Text(_fetchConnected ? 'Fetch ●' : 'Fetch ○',
                  style: const TextStyle(
                      fontSize: 11, color: OutrideColors.obsidianMuted)),
            ]),
          ),
        ]),
      ),
    ]);
  }

  Widget _glassChromeButton() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Container(
          decoration: BoxDecoration(
            color: OutrideColors.obsidianPanel.withValues(alpha: 0.45),
            border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
            borderRadius: BorderRadius.circular(12),
          ),
          child: IconButton(
            tooltip: 'Show toolbar',
            icon: const Icon(Icons.menu,
                color: OutrideColors.obsidianText, size: 20),
            onPressed: () => setState(() {
              _chromePinned = true;
            }),
          ),
        ),
      ),
    );
  }

  Widget _ribbonBtn(
      OutrideDest d, OutrideDest dest, void Function(OutrideDest) go) {
    final active = d == dest;
    return Semantics(
      selected: active,
      button: true,
      label: _destLabel(d),
      child: Tooltip(
        message: _destLabel(d),
        child: InkWell(
          onTap: () => go(d),
          child: Container(
            width: 36,
            height: 36,
            margin: const EdgeInsets.symmetric(vertical: 3),
            decoration: BoxDecoration(
              color: active
                  ? OutrideColors.obsidianAccentStrong.withValues(alpha: 0.25)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(_destIcon(d),
                size: 19,
                color: active
                    ? OutrideColors.obsidianAccent
                    : OutrideColors.obsidianMuted),
          ),
        ),
      ),
    );
  }

  static IconData _destIcon(OutrideDest d) => switch (d) {
        OutrideDest.home => Icons.home,
        OutrideDest.systems => Icons.hub,
        OutrideDest.sensors => Icons.tune,
        OutrideDest.fetch => Icons.radar,
        OutrideDest.settings => Icons.settings,
      };

  static IconData _androidDestIcon(OutrideDest d) => switch (d) {
        OutrideDest.home => Icons.map_outlined,
        OutrideDest.systems => Icons.hub,
        OutrideDest.sensors => Icons.sensors,
        OutrideDest.fetch => Icons.radar,
        OutrideDest.settings => Icons.settings,
      };
  static String _androidDestLabel(OutrideDest d) => switch (d) {
        OutrideDest.home => 'Map',
        OutrideDest.systems => 'Systems',
        OutrideDest.sensors => 'Sensors',
        OutrideDest.fetch => 'Fetch',
        OutrideDest.settings => 'Settings',
      };
  static String _destLabel(OutrideDest d) => switch (d) {
        OutrideDest.home => 'Home',
        OutrideDest.systems => 'Systems',
        OutrideDest.sensors => 'Sensors',
        OutrideDest.fetch => 'Fetch',
        OutrideDest.settings => 'Settings',
      };
}
