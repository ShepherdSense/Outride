import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../services/build_age.dart';
import '../services/health.dart';
import '../services/operator_pose.dart';
import '../services/geo_projection.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../utils/field_map_transform.dart';
import '../widgets/home_device_list.dart';
import '../widgets/live_dot.dart';
import '../utils/shell_layout.dart';
import '../widgets/outride_motion.dart';
import 'dashboard.dart' show eventSizeColor;
import 'events_list_screen.dart';
import 'fleet_screen.dart';
import 'hunt_screen.dart';
import 'radios_links_screen.dart';
import '../services/maplibre_offline.dart';
import '../widgets/maplibre_basemap.dart';
import 'tracking.dart';

/// Picture — the one-glance watch view AND the home page (tab 0,
/// the first thing that loads). Locked layout (2026-12-09): the
/// START button sits at the TOP and turns green while running; the
/// live map follows; scroll down and the bottom lists every
/// connection the app has ([HomeDeviceList]) — all Wi-Fi nodes, all
/// BLE devices, all of it, each showing the port it came in on.
/// Answers one question: is anything coming, where, and how far?
/// Mock structure (outride-ui-mock.html): centered verdict, compact
/// live GPS map where the mock's radar scope sits, 2x2 readout grid
/// from the nearest-event data, callout card, full-width fleet chip,
/// node health row — then the working controls the mock does not
/// show: radios/links, voice/HUNT, latest-events tail, and the
/// connection list.
///
/// Honesty contract, same as the old Alerts tab this replaces:
/// direction, distance, speed and heading come ONLY from the fused
/// track estimate ([AppState.track]) — null fields are shown as "—",
/// never invented. With 2 radios the app is a single-link tripwire:
/// it can say a link was disturbed and how big the dip was, not where
/// the mover is. The banner states follow proposal §4
/// (outride-ui-simplification.md), building on the old Alerts tab's
/// precedence — a detection always wins, a failed or partial system
/// is never green, CLEAR only when the system can vouch. POSSIBLE
/// MOVEMENT (amber) and TRACK (red, only when a fused track is
/// INBOUND) are new Picture states: the old panel titled the
/// detected state DETECTED and had no TRACK state at all.
class PictureScreen extends StatelessWidget {
  const PictureScreen(
      {super.key, required this.state, this.windowsImmersive = false});

  final AppState state;

  /// True only in shell immersive mode (START auto-hide). When the
  /// operator pins chrome back, Home returns to the normal layout.
  final bool windowsImmersive;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final windowsHub =
            outrideWindowsHub(width: MediaQuery.sizeOf(context).width);
        if (windowsHub) return _windowsHome(context);
        if (outrideIsAndroid()) return _androidMissionHome(context);
        return ListView(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 18),
          children: [
            // Locked layout: START sits at the top. Hit it, it
            // turns green, and we're going.
            _startStopButton(),
            const SizedBox(height: 14),
            _statusBanner(),
            const SizedBox(height: 14),
            _LiveMapCard(state: state),
            const SizedBox(height: 14),
            _readoutGrid(),
            const SizedBox(height: 14),
            _callout(),
            if (state.events.isNotEmpty) ...[
              const SizedBox(height: 14),
              _eventDetail(),
            ],
            // The big ASK OUTRIDE button lived here until Dec 11,
            // 2026 — Jeremy: home was looking too busy. The AI
            // (typed chat + voice call) is its own nav section
            // between Home and Sensors now (phone icon).

            if (buildAgeWarning(now: DateTime.now()) != null) ...[
              const SizedBox(height: 14),
              _buildAgeBanner(),
            ],

            const SizedBox(height: 14),
            _voiceRow(context),

            // Devices/connections moved to Systems (Jeremy,
            // Dec 16) — Home is a clean map + status.

            const SizedBox(height: 14),
            const _ScopeNote(),
          ],
        );
      },
    );
  }

  // Android mission-control home (Jeremy Dec 17, Drone Forge-inspired
  // original): map-centered fleet ops, readiness GO/HOLD, diagnostics,
  // topology chain, direct command, event log. Honest state only.
  Widget _androidMissionHome(BuildContext context) {
    _autoGpsAndMap();
    final b = _bannerState(androidMission: true);
    final h = state.health;
    final fetch = state.fetchDriver?.isConnectedAt(DateTime.now()) ?? false;
    final ready = state.polling && h.level == Coverage.ok;
    return ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
        children: [
          Row(children: [
            // Cooper faded-ComTacs mark (Jeremy, Dec 18) replaces the
            // radar/target glyph left of OUTRIDE; matches launcher icon.
            ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.asset('assets/icon/outride_mark_header.png',
                    width: 36, height: 36)),
            const SizedBox(width: 10),
            const Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text('OUTRIDE',
                      style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 2.4,
                          color: OutrideColors.onDark)),
                  Text('MISSION CONTROL · PROTECT THE HERD',
                      style: TextStyle(
                          fontSize: 9,
                          letterSpacing: 1.6,
                          color: OutrideColors.missionMuted)),
                ])),
            // No LIVE/SIM chip top-right (Jeremy, Dec 18).
          ]),
          const SizedBox(height: 8),
          Wrap(spacing: 6, runSpacing: 6, children: [
            OutrideChip(label: b.title, color: b.color),
            const OutrideChip(
                label: 'FLEET OPS MAP', color: OutrideColors.missionAccent),
            OutrideChip(
                label: '${h.liveLinks}/${h.expectedLinks} LINKS',
                color: h.liveLinks > 0
                    ? OutrideColors.green
                    : OutrideColors.muted),
          ]),
          const SizedBox(height: 10),
          // No glass tiles on Android main screen (Jeremy,
          // Dec 18 evening) — map only; panels below carry status.
          _LiveMapCard(state: state, mapHeight: 340),
          const SizedBox(height: 10),
          _missionPanel(
              'LAUNCH READINESS',
              ready ? 'GO' : 'HOLD',
              ready ? OutrideColors.green : OutrideColors.red,
              Column(children: [
                _readyRow(
                    'Perimeter', state.polling && h.level != Coverage.blind),
                _readyRow('Link coverage', h.level == Coverage.ok),
                _readyRow('Voice alerts', state.alertsEnabled),
                _readyRow('Fetch ball', fetch),
                const SizedBox(height: 8),
                Align(
                    alignment: Alignment.centerLeft,
                    child: Text(b.subtitle,
                        style: const TextStyle(
                            fontSize: 11,
                            letterSpacing: 1.2,
                            color: OutrideColors.missionMuted))),
              ])),
          const SizedBox(height: 10),
          _missionPanel(
              'DIAGNOSTICS',
              '${state.driverStatuses.length} DRIVERS',
              OutrideColors.missionAccent,
              Column(children: [
                _diagBar(
                    'Link directions',
                    h.expectedLinks == 0 ? 0 : h.liveLinks / h.expectedLinks,
                    '${h.liveLinks}/${h.expectedLinks}'),
                _diagBar(
                    'Disturbed links',
                    h.liveLinks == 0
                        ? 0
                        : (state.disturbedLinks.length / h.liveLinks)
                            .clamp(0, 1),
                    '${state.disturbedLinks.length}',
                    color: state.disturbedLinks.isEmpty
                        ? OutrideColors.green
                        : OutrideColors.red),
              ])),
          const SizedBox(height: 10),
          _readoutGrid(),
          const SizedBox(height: 10),
          _callout(androidMission: true),
          if (state.events.isNotEmpty) ...[
            const SizedBox(height: 10),
            _eventDetail(androidMission: true)
          ],
          const SizedBox(height: 10),
          _missionPanel(
              'LINK TOPOLOGY',
              fetch ? 'FETCH REPORTING' : 'LOCAL',
              fetch ? OutrideColors.green : OutrideColors.missionMuted,
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                _topoNode(Icons.sensors, 'SENSORS', h.liveLinks > 0),
                const Expanded(
                    child: Divider(color: OutrideColors.missionBorder)),
                _topoNode(Icons.phone_android, 'EUD', true),
                const Expanded(
                    child: Divider(color: OutrideColors.missionBorder)),
                _topoNode(Icons.radar, 'FETCH', fetch),
                const Expanded(
                    child: Divider(color: OutrideColors.missionBorder)),
                _topoNode(Icons.hub, 'CoT OUT', state.settings.cotEmitEnabled),
              ])),
          const SizedBox(height: 10),
          _missionPanel(
              'DIRECT COMMAND',
              state.polling ? 'ACTIVE' : 'PAUSED',
              state.polling ? OutrideColors.green : OutrideColors.muted,
              Column(children: [
                _startStopButton(),
                const SizedBox(height: 10),
                _voiceRow(context),
              ])),
          const SizedBox(height: 10),
          _timelineTail(context, androidMission: true),
          if (buildAgeWarning(now: DateTime.now()) != null) ...[
            const SizedBox(height: 10),
            _buildAgeBanner(androidMission: true)
          ],
          const SizedBox(height: 10),
          const _ScopeNote(),
        ]);
  }

  Widget _missionPanel(String title, String badge, Color color, Widget child) =>
      Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
              color: OutrideColors.missionPanel,
              border: Border.all(color: OutrideColors.missionBorder),
              borderRadius: BorderRadius.circular(14)),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                  child: Text(title,
                      style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.8,
                          color: OutrideColors.missionMuted))),
              OutrideChip(label: badge, color: color)
            ]),
            const SizedBox(height: 12),
            child,
          ]));
  Widget _readyRow(String label, bool go) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(children: [
        Expanded(
            child: Text(label,
                style: const TextStyle(
                    color: OutrideColors.onDark, fontSize: 13))),
        Text(go ? '[ GO ]' : '[ HOLD ]',
            style: TextStyle(
                fontFamily: OutrideType.mono,
                fontWeight: FontWeight.w800,
                color: go ? OutrideColors.green : OutrideColors.red)),
      ]));
  Widget _diagBar(String label, double v, String value,
          {Color color = OutrideColors.green}) =>
      Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: [
            SizedBox(
                width: 120,
                child: Text(label.toUpperCase(),
                    style: const TextStyle(
                        fontSize: 10,
                        letterSpacing: 1,
                        color: OutrideColors.missionMuted))),
            Expanded(
                child: LinearProgressIndicator(
                    value: v.clamp(0, 1),
                    minHeight: 5,
                    backgroundColor: OutrideColors.missionPanel2,
                    color: OutrideColors.green)),
            const SizedBox(width: 10),
            Text(value, style: OutrideType.rowValue(OutrideColors.onDark)),
          ]));
  Widget _topoNode(IconData icon, String label, bool on) => Column(children: [
        Icon(icon,
            color: on ? OutrideColors.green : OutrideColors.muted, size: 22),
        const SizedBox(height: 4),
        Text(label,
            style: TextStyle(
                fontSize: 8,
                letterSpacing: 1,
                color: on ? OutrideColors.onDark : OutrideColors.muted)),
      ]);

  /// Concept C Map-First Minimal (Windows hub only, Dec 17):
  /// full-width map, floating status/readout cards below, big
  /// status, few controls. Android layout below is untouched.
  Widget _windowsHome(BuildContext context) {
    _autoGpsAndMap();
    final b = _bannerState(windowsHub: true);
    final fetch = state.fetchDriver?.isConnectedAt(DateTime.now()) ?? false;
    // Whole first home screen is the map (Jeremy, Dec 18 evening):
    // no boxes below it, no header row. Status/start/alerts/hunt
    // live on the floating glass tiles; map drags + pinch/wheel
    // zooms. Immersive (START fullscreen) is the same surface.
    return _windowsImmersiveHome(context, b, fetch);
  }

  /// Fullscreen/START (Jeremy Dec 18): MapLibre map fills screen,
  /// floating glass tiles slide up the right side in a neat stack
  /// (lead/trail stagger). Exact stack: Drivers & Links, Fetch,
  /// Alert + alert on/off toggle tiles; bigger Distance /
  /// Direction / Speed / Confidence tiles; under them small
  /// GPS / health toggle buttons. No description waste.
  Widget _windowsImmersiveHome(BuildContext context,
      ({Color color, String title, String subtitle}) b, bool fetch) {
    _autoGpsAndMap();
    // Fill the actual body area (shell ribbon/dock shrink it);
    // sizing to the whole window clipped the glass stack at the
    // right edge maximized (Dec 18 verify).
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth.isFinite ? c.maxWidth : MediaQuery.sizeOf(context).width;
      final hgt = c.maxHeight.isFinite
          ? c.maxHeight
          : MediaQuery.sizeOf(context).height;
      return SizedBox(
        width: w,
        height: hgt,
        child: ClipRect(
          child: Stack(children: [
            Positioned.fill(
                child: _LiveMapCard(
                    state: state, fullscreen: true, mapHeight: hgt)),
            Positioned(
              right: 14,
              top: 14,
              bottom: 14,
              width: 300,
              child:
                  SingleChildScrollView(
                  hitTestBehavior: HitTestBehavior.deferToChild,
                  child: _glassStack(context, b, fetch)),
            ),
          ]),
        ),
      );
    });
  }

  /// Floating glass tile stack (Jeremy Dec 18): Drivers & Links,
  /// Fetch, Alert + on/off; bigger Distance/Direction/Speed/
  /// Confidence; under, small GPS/health toggles. Lead/trail
  /// slide-up stagger. Used fullscreen, Windows home, Android home.
  Widget _glassStack(BuildContext context,
      ({Color color, String title, String subtitle}) b, bool fetch) {
    final h = state.health;
    final t = state.track;
    final e = state.events.isEmpty ? null : state.events.first;
    final distM = t == null
        ? null
        : math.sqrt(math.pow(t.x - state.defended.x, 2) +
            math.pow(t.y - state.defended.y, 2));
    final conf = state.trackConfidence?.displayed ?? e?.aiConfidence;

    Widget toggleTile(int i, String label, String value, Color color,
        {bool? on, VoidCallback? onTap}) {
      return _floatUp(
        i,
        _glassPanel(
          padding: EdgeInsets.zero,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(label,
                          style: const TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1.4,
                              color: Color(0xFFB8BEC4))),
                      Text(value,
                          style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: color.withValues(alpha: 0.92)),
                          overflow: TextOverflow.ellipsis),
                    ],
                  ),
                ),
                if (on != null)
                  Switch(
                    value: on,
                    onChanged: (_) => onTap?.call(),
                    activeThumbColor: OutrideColors.missionAccent,
                  ),
              ]),
            ),
          ),
        ),
      );
    }

    Widget bigTile(int i, String label, String value) {
      return _floatUp(
        i,
        _glassPanel(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label,
                  style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.4,
                      color: Color(0xFFB8BEC4))),
              Text(value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFFE8EAEC))),
            ],
          ),
        ),
      );
    }

    Widget smallToggle(String label, bool on, VoidCallback onTap) {
      return _glassPanel(
        padding: EdgeInsets.zero,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(on ? Icons.toggle_on : Icons.toggle_off,
                  size: 20,
                  color: on
                      ? OutrideColors.missionAccent
                      : const Color(0xFF8A8F94)),
              const SizedBox(width: 6),
              Text(label,
                  style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.2,
                      color: Color(0xFFD6D9DC))),
            ]),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        toggleTile(
            0,
            'DRIVERS & LINKS',
            '${h.liveLinks}/${h.expectedLinks} LINKS LIVE',
            h.level == Coverage.blind
                ? OutrideColors.red
                : OutrideColors.green),
        const SizedBox(height: 8),
        toggleTile(1, 'FETCH', fetch ? 'REPORTING' : 'NOT REPORTING',
            fetch ? OutrideColors.missionAccent : const Color(0xFFB8BEC4)),
        const SizedBox(height: 8),
        toggleTile(2, 'ALERT', b.title, b.color,
            on: state.alertsEnabled, onTap: state.toggleAlerts),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(
              child: bigTile(3, 'DISTANCE',
                  distM == null ? '—' : '≈${distM.toStringAsFixed(0)} m')),
          const SizedBox(width: 8),
          Expanded(
              child: bigTile(
                  4,
                  'DIRECTION',
                  t == null
                      ? '—'
                      : '${t.headingCompass} ${t.headingDeg?.toStringAsFixed(0) ?? '—'}°')),
        ]),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
              child: bigTile(
                  5,
                  'SPEED',
                  t?.speedMps == null
                      ? '—'
                      : '${t!.speedMps!.toStringAsFixed(1)} m/s')),
          const SizedBox(width: 8),
          Expanded(
              child: bigTile(6, 'CONFIDENCE',
                  conf == null ? '—' : '${(conf * 100).toStringAsFixed(0)}%')),
        ]),
        const SizedBox(height: 12),
        _floatUp(
          7,
          Wrap(spacing: 8, runSpacing: 8, children: [
            smallToggle('GPS', state.mapOperatorIsLive, () async {
              if (state.mapOperatorIsLive) {
                await state.stopLiveGps();
              } else {
                await state.startLiveGps();
                state.setLiveGpsFollow(true);
              }
            }),
            smallToggle('FOLLOW', state.liveGpsFollow,
                () => state.setLiveGpsFollow(!state.liveGpsFollow)),
            smallToggle(
                'MAP',
                MapLibreOffline.instance.state.value == MapOfflineState.saved,
                _downloadMapHere),
            smallToggle('ALERTS', state.alertsEnabled, state.toggleAlerts),
            smallToggle('HUNT', state.huntSession != null, () {
              if (state.huntSession != null) {
                state.endHuntSession();
              } else {
                Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => HuntScreen(state: state)));
              }
            }),
            smallToggle('HEALTH', h.level != Coverage.blind, () {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                  content: Text(
                      'HEALTH: ${h.liveLinks}/${h.expectedLinks} LINKS · ${h.level.name.toUpperCase()}')));
            }),
          ]),
        ),
        const SizedBox(height: 12),
        _floatUp(
            8,
            _glassPanel(
                padding: const EdgeInsets.all(10), child: _startStopButton())),
      ],
    );
  }

  // Panel stack prefs survive rebuilds (poll ticks) within session.
  static bool _gpsAutoTried = false;
  static bool _mapAutoTried = false;

  Widget _floatUp(int index, Widget child) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 520 + index * 80),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Opacity(
          opacity: t,
          child: Transform.translate(
              offset: Offset(0, 30 * (1 - t)), child: child)),
      child: child,
    );
  }


  /// Windows launch (Jeremy, Dec 18): auto-start GPS and
  /// auto-download the USGS topo pack (~2.2 km, existing caps) for
  /// the current area; cached offline, deduped, honest status.
  /// Follow is forced once at auto-start only — FOLLOW OFF sticks.
  void _autoGpsAndMap() {
    if (_mapAutoTried && state.liveOperatorFix != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _downloadMapHere());
      return;
    }
    if (_mapAutoTried) return;
    if (state.liveGpsState == LiveGpsState.off && !_gpsAutoTried) {
      _gpsAutoTried = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await state.startLiveGps();
        if (state.liveOperatorFix != null && !_mapAutoTried) {
          _mapAutoTried = true;
          state.setLiveGpsFollow(true);
          await _downloadMapHere();
        }
      });
    } else if (state.liveOperatorFix != null) {
      _mapAutoTried = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _downloadMapHere());
    }
  }

  /// Auto-download the MapLibre offline area around the live fix
  /// (imagery/topo + DEM hillshade tiles in the style).
  Future<void> _downloadMapHere() async {
    final fix = state.liveOperatorFix;
    if (fix == null || !usgsCovers(fix.lat, fix.lon)) return;
    await MapLibreOffline.instance.ensureArea(fix.lat, fix.lon);
  }

  Widget _glassPanel({required Widget child, EdgeInsets? padding}) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            // Transparent gray glass, low contrast (Jeremy Dec 17).
            color: const Color(0xFF8A8F94).withValues(alpha: 0.16),
            border: Border.all(color: Colors.white.withValues(alpha: 0.13)),
            borderRadius: BorderRadius.circular(16),
            boxShadow: [
              BoxShadow(
                  color: Colors.black.withValues(alpha: 0.22),
                  blurRadius: 24,
                  offset: const Offset(0, 8)),
            ],
          ),
          child: child,
        ),
      ),
    );
  }


  /// Banner state, per proposal §4: a detection always wins;
  /// otherwise a failed or partial system is never green; CLEAR only
  /// when the system can vouch. POSSIBLE MOVEMENT (amber) is a
  /// disturbed link with no fused track; TRACK (red) needs a fused
  /// track that is INBOUND. (The old Alerts tab's panel titled the
  /// detected state DETECTED and had no TRACK state.)
  ({Color color, String title, String subtitle}) _bannerState(
      {bool windowsHub = false, bool androidMission = false}) {
    final disturbed = state.disturbedLinks;
    final idle = !state.polling;
    final detected = !idle && disturbed.isNotEmpty;
    final h = state.health;
    final t = state.track;
    if (idle) {
      return (
        color: OutrideColors.muted,
        title: 'PAUSED',
        subtitle: 'PRESS START TO BEGIN MONITORING',
      );
    }
    if (detected && t != null && t.relation == 'INBOUND') {
      return (
        color: OutrideColors.red,
        title: 'TRACK',
        subtitle: 'TRACK — INBOUND · ${t.headingCompass} '
            '${t.headingDeg?.toStringAsFixed(0) ?? '—'}° · '
            '${t.speedMps?.toStringAsFixed(1) ?? '—'} M/S',
      );
    }
    if (detected) {
      return (
        color: androidMission
            ? OutrideColors.missionAccent
            : windowsHub
                ? OutrideColors.obsidianAccent
                : OutrideColors.amber,
        title: 'POSSIBLE MOVEMENT',
        subtitle: '${disturbed.length} LINK DIRECTION(S) DISTURBED',
      );
    }
    if (h.level == Coverage.blind) {
      return (
        color: OutrideColors.red,
        title: 'NO DATA',
        subtitle: 'NOT MONITORING — CLEAR CANNOT BE ASSUMED',
      );
    }
    if (h.level == Coverage.degraded) {
      return (
        color: (windowsHub || androidMission)
            ? OutrideColors.red
            : OutrideColors.orange,
        title: 'DEGRADED',
        // v0.29.2: the subtitle names the actual reason
        // (see degradedSubtitle) — never "CLEAR ON 12 OF 12"
        // under a DEGRADED banner.
        subtitle: degradedSubtitle(h),
      );
    }
    if (h.level == Coverage.starting) {
      return (
        color: OutrideColors.muted,
        title: 'STARTING',
        subtitle: 'WAITING FOR LINK DATA',
      );
    }
    return (
      color: OutrideColors.green,
      title: 'CLEAR',
      subtitle: 'MONITORING ${h.liveLinks} LINK DIRECTION(S)',
    );
  }

  /// Mock verdict: big centered title (34 px) + dim subtitle
  /// (17 px). The LIVE/SIM chip stays in the top row — the mock
  /// puts SIMULATED in the top bar, and the banner is the only
  /// place on this screen that still says which mode is live.
  Widget _statusBanner() {
    final b = _bannerState();
    final live = !state.settings.simulatedMode;
    return OutridePanel(
      glow: b.color,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // The LIVE chip is one character wider than SIM; without
              // the shrink-wrap the row overflows a 360 px phone in
              // LIVE mode (11 px) — the default since v0.29.7. The
              // label scales down only when it must; in SIM mode it
              // renders exactly as before (Flexible is loose, so the
              // Spacer still pins the chip right).
              Flexible(
                child: FittedBox(
                  alignment: Alignment.centerLeft,
                  fit: BoxFit.scaleDown,
                  child: Text('PERIMETER STATUS', style: OutrideType.section()),
                ),
              ),
              const Spacer(),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  border: Border.all(color: OutrideColors.border),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Live dot pulses slowly (green = live status);
                    // SIM is a static orange dot. The label
                    // crossfades on a mode change.
                    LiveDot(
                      color: live ? OutrideColors.green : OutrideColors.orange,
                      size: 7,
                      pulsing: live,
                    ),
                    const SizedBox(width: 7),
                    AnimatedSwitcher(
                      duration: OutrideMotion.fast,
                      switchInCurve: OutrideMotion.curve,
                      switchOutCurve: OutrideMotion.curve,
                      transitionBuilder: (child, animation) => FadeTransition(
                        opacity: animation,
                        child: child,
                      ),
                      child: Text(
                        live ? 'LIVE' : 'SIM',
                        key: ValueKey<bool>(live),
                        style: OutrideType.chip(live
                                ? OutrideColors.green
                                : OutrideColors.orange)
                            .copyWith(fontSize: 10),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                b.title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 34,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 0.5,
                  color: b.color,
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            // The banner title doubles as the verdict word; the
            // subtitle is the plain-language reading of it.
            switch (b.title) {
              'CLEAR' => 'Nothing moving inside the perimeter.',
              'POSSIBLE MOVEMENT' =>
                'Something disturbed the RF field. Not confirmed yet.',
              'TRACK' => 'A fused track is closing on your position.',
              'DEGRADED' => b.subtitle,
              'NO DATA' => 'Not monitoring — clear cannot be assumed.',
              'STARTING' => 'Waiting for link data.',
              _ => 'Press START to begin monitoring.',
            },
            textAlign: TextAlign.center,
            style: const TextStyle(
                fontSize: 17, color: OutrideColors.dim, height: 1.4),
          ),
          const SizedBox(height: 4),
          Center(
            child: Text(b.subtitle,
                textAlign: TextAlign.center, style: OutrideType.section(11)),
          ),
        ],
      ),
    );
  }

  /// 2x2 readout grid from the nearest-event data (mock .readout):
  /// Distance / Direction / Speed / Confidence. Every cell reads
  /// "—" without a fused track — position, heading and speed need
  /// 3+ mesh nodes and are never guessed from one link.
  Widget _readoutGrid() {
    final t = state.track;
    final e = state.events.isEmpty ? null : state.events.first;
    final distM = t == null
        ? null
        : math.sqrt(math.pow(t.x - state.defended.x, 2) +
            math.pow(t.y - state.defended.y, 2));
    final conf = state.trackConfidence?.displayed ?? e?.aiConfidence;
    return Column(
      children: [
        Row(
          children: [
            Expanded(
                child: _readoutCell('Distance',
                    distM == null ? '—' : '≈ ${distM.toStringAsFixed(0)} m')),
            const SizedBox(width: 10),
            Expanded(
                child: _readoutCell(
                    'Direction',
                    t == null
                        ? '—'
                        : '${t.headingCompass} '
                            '${t.headingDeg?.toStringAsFixed(0) ?? '—'}°')),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
                child: _readoutCell(
                    'Speed',
                    t?.speedMps == null
                        ? '—'
                        : '${t!.speedMps!.toStringAsFixed(1)} m/s')),
            const SizedBox(width: 10),
            Expanded(
                child: _readoutCell(
                    'Confidence',
                    conf == null
                        ? '—'
                        : '${(conf * 100).toStringAsFixed(0)}%')),
          ],
        ),
      ],
    );
  }

  Widget _readoutCell(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: OutrideColors.surface,
        border: Border.all(color: OutrideColors.border),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label.toUpperCase(),
              style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: OutrideColors.faint)),
          const SizedBox(height: 4),
          Text(value,
              style: const TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w800,
                  color: OutrideColors.onDark)),
        ],
      ),
    );
  }

  /// Mock callout: title + body, border tinted by banner state.
  /// Carries the first honesty note when there is no fused track:
  /// direction / distance / speed need 3+ nodes. The second note
  /// (size and AI labels are heuristic estimates) lives in the
  /// scope note at the bottom of the screen.
  Widget _callout({bool windowsHub = false, bool androidMission = false}) {
    final b =
        _bannerState(windowsHub: windowsHub, androidMission: androidMission);
    final disturbed = state.disturbedLinks;
    final t = state.track;
    final e = state.events.isEmpty ? null : state.events.first;
    final String title;
    final String body;
    if (!state.polling) {
      title = 'Monitoring paused';
      body = 'Press START — nothing is being watched right now.';
    } else if (t != null && t.relation == 'INBOUND') {
      title = 'Act now — closing on you';
      final distM = math.sqrt(math.pow(t.x - state.defended.x, 2) +
          math.pow(t.y - state.defended.y, 2));
      final eta = t.speedMps != null && t.speedMps! > 0
          ? (distM / t.speedMps!).round()
          : null;
      body = 'A fused track is inbound from the ${t.headingCompass}, '
          'about ${distM.toStringAsFixed(0)} m out'
          '${eta != null ? ', roughly $eta seconds away' : ''}. '
          '${e?.aiLabel != null ? 'Possible ${e!.aiLabel} (estimate). ' : ''}'
          // Honest wording (v0.29.2 review): a fused track here
          // comes from disturbed mesh links alone — one RF
          // modality, no second sensor required — so the callout
          // must not claim two sensors corroborate.
          'A fused mesh track, not a maybe.';
    } else if (disturbed.isNotEmpty) {
      title = 'Possible movement — not confirmed';
      body = '${disturbed.length} link direction(s) disturbed. '
          'Direction, distance and speed need 3+ nodes — with 2 '
          'radios this is a single-link tripwire, so where it is '
          'cannot be said yet.';
    } else if (e == null) {
      title = 'Perimeter quiet';
      body = 'No crossings detected yet. Direction, distance and '
          'speed need 3+ nodes — with 2 radios this is a '
          'single-link tripwire.';
    } else {
      title = 'Latest crossing ${_fmtTime(e.timestamp)}';
      body = 'Size ${e.sizeEstimate} (estimate) · dip '
          '-${e.dipDepth.toStringAsFixed(0)} on ${shortLinkKey(e.linkKey)}. '
          'Size and AI labels are heuristic estimates, not identification.';
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      decoration: BoxDecoration(
        color: windowsHub && state.polling
            ? OutrideColors.missionBg.withValues(alpha: 0.38)
            : OutrideColors.surface2,
        border: Border.all(color: b.color.withAlpha(120)),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: OutrideColors.onDark)),
          const SizedBox(height: 2),
          Text(body,
              style: const TextStyle(
                  fontSize: 17, color: OutrideColors.onDark, height: 1.45)),
        ],
      ),
    );
  }

  /// Nearest-event detail rows (time / direction / distance /
  /// speed / movement / link / dip / AI classify), mock panel
  /// styling. Only when an event exists.
  Widget _eventDetail({bool windowsHub = false, bool androidMission = false}) {
    final e = state.events.first;
    final t = state.track;
    var sizeColor = eventSizeColor(e.sizeEstimate);
    if ((windowsHub || androidMission) && sizeColor == OutrideColors.amber) {
      sizeColor = androidMission
          ? OutrideColors.missionAccent
          : OutrideColors.obsidianAccent;
    }
    final distM = t == null
        ? null
        : math.sqrt(math.pow(t.x - state.defended.x, 2) +
            math.pow(t.y - state.defended.y, 2));
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('NEAREST EVENT', style: OutrideType.section()),
              const Spacer(),
              OutrideChip(label: 'SIZE ${e.sizeEstimate}', color: sizeColor),
            ],
          ),
          const SizedBox(height: 12),
          _dataRow('TIME', _fmtTime(e.timestamp), OutrideColors.onDark),
          const SizedBox(height: 6),
          _dataRow(
              'DIRECTION',
              t == null
                  ? '—'
                  : '${t.headingCompass} '
                      '${t.headingDeg?.toStringAsFixed(0) ?? '—'}°',
              OutrideColors.onDark),
          const SizedBox(height: 6),
          _dataRow(
              'DISTANCE',
              distM == null
                  ? '—'
                  : '≈ ${distM.toStringAsFixed(0)} M FROM DEFENDED (EST)',
              OutrideColors.onDark),
          const SizedBox(height: 6),
          _dataRow(
              'SPEED',
              t?.speedMps == null
                  ? '—'
                  : '${t!.speedMps!.toStringAsFixed(1)} M/S (EST)',
              OutrideColors.onDark),
          const SizedBox(height: 6),
          _dataRow(
              'MOVEMENT',
              t?.relation ?? '—',
              t?.relation == 'INBOUND'
                  ? OutrideColors.red
                  : OutrideColors.onDark),
          const SizedBox(height: 6),
          _dataRow('LINK', shortLinkKey(e.linkKey), OutrideColors.onDark),
          const SizedBox(height: 6),
          _dataRow('DIP', '-${e.dipDepth.toStringAsFixed(0)} EST',
              OutrideColors.red),
          const SizedBox(height: 6),
          _dataRow(
              'AI CLASSIFY',
              e.aiLabel == null
                  ? '—'
                  : e.aiConfidence == null
                      ? '${e.aiLabel} EST'
                      : '${e.aiLabel} ${(e.aiConfidence! * 100).toStringAsFixed(0)}% EST',
              OutrideColors.purple),
        ],
      ),
    );
  }

  Widget _dataRow(String label, String value, Color color) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 110, child: Text(label, style: OutrideType.rowLabel())),
        Expanded(child: Text(value, style: OutrideType.rowValue(color))),
      ],
    );
  }

  /// One big action, full width, 56 px tall. Idle: the theme's
  /// filled amber primary style (2026-11-25 direction). Running:
  /// filled GREEN with dark text — green means going, and the
  /// label says so ("RUNNING — TAP TO STOP"). The green is a
  /// running-state signal, not a second accent: the warm amber
  /// accent still owns every other primary action on the page.
  Widget _startStopButton() {
    final running = state.polling;
    return SizedBox(
      width: double.infinity,
      height: 56,
      child: ElevatedButton(
        style: running
            ? ButtonStyle(
                backgroundColor:
                    const WidgetStatePropertyAll(OutrideColors.green),
                foregroundColor:
                    const WidgetStatePropertyAll(OutrideColors.background),
                shape: WidgetStateProperty.all(RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20))),
                padding: WidgetStateProperty.all(
                    const EdgeInsets.symmetric(horizontal: 22, vertical: 12)),
                textStyle: WidgetStateProperty.all(const TextStyle(
                  fontFamily: OutrideType.mono,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.5,
                  fontSize: 13,
                )),
              )
            : null,
        onPressed: running ? () => state.stop(operator: true) : state.start,
        child: Text(running ? 'RUNNING — TAP TO STOP' : 'START'),
      ),
    );
  }

  /// Fleet chip, mock style: full-width, surface-2, purple border,
  /// 60 px, main line 17 px + dim sub-line, chevron. Tap opens the
  /// Fleet screen (PIN dialer lives there, unchanged).
  // ignore: unused_element — moved to Systems Dec 16; kept for reuse there
  Widget _fleetChip(BuildContext context) {
    final inFleet = state.inFleet;
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => FleetScreen(state: state),
          ),
        );
      },
      child: Container(
        constraints: const BoxConstraints(minHeight: 60),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: OutrideColors.surface2,
          border: Border.all(color: OutrideColors.purpleStrong),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    state.fleetSummary,
                    style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.5,
                        color: inFleet
                            ? OutrideColors.green
                            : OutrideColors.onDark),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    inFleet
                        ? 'Tap to view members, chat and fleet settings'
                        : 'Tap to join or manage the fleet with a 4-digit PIN',
                    style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: OutrideColors.dim,
                        height: 1.35),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right,
                color: OutrideColors.faint, size: 22),
          ],
        ),
      ),
    );
  }

  /// Node health row (mock .fleet): one cell per node, dot + label.
  /// Dot color is link freshness (green/amber/red/grey), same
  /// derivation as the Field map health overlay.
  // ignore: unused_element — moved to Systems Dec 16; kept for reuse there
  Widget _nodeHealthRow() {
    final nodes = state.effectiveNodes.values.toList();
    if (nodes.isEmpty) {
      return const Text('NO NODES YET — START POLLING FIRST',
          style: TextStyle(fontSize: 12, color: OutrideColors.faint));
    }
    final health = state.nodeHealthMap;
    return Row(
      children: [
        for (var i = 0; i < nodes.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
              decoration: BoxDecoration(
                color: OutrideColors.surface,
                border: Border.all(color: OutrideColors.border),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                children: [
                  Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: switch (health[nodes[i].nodeId]) {
                        NodeHealthStatus.ok => OutrideColors.green,
                        NodeHealthStatus.degraded => OutrideColors.amber,
                        NodeHealthStatus.dead => OutrideColors.red,
                        _ => OutrideColors.faint,
                      },
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${nodes[i].displayName.toUpperCase()} · '
                    '${switch (health[nodes[i].nodeId]) {
                      NodeHealthStatus.ok => 'SYNC',
                      NodeHealthStatus.degraded => 'STALE',
                      NodeHealthStatus.dead => 'DEAD',
                      _ => '—',
                    }}',
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: OutrideColors.dim),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildAgeBanner({bool androidMission = false}) {
    final warning = buildAgeWarning(now: DateTime.now())!;
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'BUILD AGE',
            style: OutrideType.section().copyWith(
              color: androidMission
                  ? OutrideColors.missionAccent
                  : OutrideColors.amber,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            warning,
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
        ],
      ),
    );
  }

  /// Voice alerts mute toggle + Hunt entry. Voice is the ideal the
  /// screen is measured against: the operator should be able to run
  /// a watch with the screen off and the voice on.
  Widget _voiceRow(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            style: OutrideButtons.outline,
            onPressed: state.toggleAlerts,
            icon: Icon(
              state.alertsEnabled ? Icons.volume_up : Icons.volume_off,
              size: 18,
            ),
            label: Text(state.alertsEnabled ? 'ALERTS ON' : 'MUTED'),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: OutlinedButton.icon(
            style: OutrideButtons.outline,
            icon: const Icon(Icons.whatshot, size: 18),
            label: const Text('HUNT'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => HuntScreen(state: state),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Compact radios + mesh-links status, tap to open the full panels
  /// (moved from the old Alerts tab — see [RadiosLinksScreen]).
  // ignore: unused_element — moved to Systems Dec 16; kept for reuse there
  Widget _radiosLinksRow(BuildContext context) {
    final drivers = state.driverStatuses.length;
    final links = state.history.length;
    final disturbed = state.disturbedLinks.length;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => RadiosLinksScreen(state: state),
        ),
      ),
      child: OutridePanel(
        child: Row(
          children: [
            Icon(Icons.sensors,
                color:
                    disturbed > 0 ? OutrideColors.amber : OutrideColors.muted,
                size: 18),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'RADIOS $drivers · LINKS $links'
                '${disturbed > 0 ? ' · $disturbed DISTURBED' : ''}',
                style: OutrideType.chip(
                    disturbed > 0 ? OutrideColors.amber : OutrideColors.muted),
              ),
            ),
            const Icon(Icons.chevron_right,
                color: OutrideColors.purple, size: 18),
          ],
        ),
      ),
    );
  }

  /// Last three events, newest first, one line each. Tap anywhere —
  /// or SEE ALL — to open the full crossing-events list with triage.
  Widget _timelineTail(BuildContext context, {bool androidMission = false}) {
    final tail = state.events.take(3).toList();
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => EventsListScreen(state: state),
        ),
      ),
      child: OutridePanel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('LATEST EVENTS', style: OutrideType.section()),
                const Spacer(),
                Text('SEE ALL', style: OutrideType.section(10)),
                const SizedBox(width: 4),
                Icon(Icons.chevron_right,
                    color: androidMission
                        ? OutrideColors.missionAccent
                        : OutrideColors.purple,
                    size: 16),
              ],
            ),
            const SizedBox(height: 10),
            if (tail.isEmpty)
              Text('NO EVENTS YET', style: OutrideType.rowLabel())
            else
              for (final e in tail)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(
                    children: [
                      Container(
                        width: 9,
                        height: 9,
                        decoration: BoxDecoration(
                          color: androidMission &&
                                  eventSizeColor(e.sizeEstimate) ==
                                      OutrideColors.amber
                              ? OutrideColors.missionAccent
                              : eventSizeColor(e.sizeEstimate),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '${_fmtTime(e.timestamp)} · ${shortLinkKey(e.linkKey)} · '
                          'SIZE ${e.sizeEstimate} EST · DIP -${e.dipDepth.toStringAsFixed(0)} EST',
                          style: OutrideType.rowValue(OutrideColors.onDark)
                              .copyWith(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
          ],
        ),
      ),
    );
  }

  String _fmtTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
}

/// Compact live GPS map for the Picture screen: the same field map
/// as [TrackingScreen] (tile packs under the field overlay — nodes,
/// links, defended point, track, operator marker), at a glance.
/// Tapping it opens the full Field Map. The map is the live GPS map
/// by Draco's call: the operator marker is the live fix when one is
/// fresh, the labelled SIM demo anchor in simulated mode, and absent
/// (with an honest status line) when there is no position at all —
/// never a fake position.
///
/// WEB: tile packs are deliberately unsupported on web
/// ([TilePackStore.supported] is false there), so on web the layer
/// fetches USGS tiles live through the web loader instead (v0.29.3)
/// — Topo by default, Imagery as the alternate, held in memory
/// only. Offline or out of coverage, the field grid + live GPS
/// position still render and the status line says so. The visitor's
/// position stays in their browser — it is never sent, stored or
/// logged.
class _LiveMapCard extends StatefulWidget {
  const _LiveMapCard(
      {required this.state, this.mapHeight = 260, this.fullscreen = false});

  final AppState state;
  final double mapHeight;
  final bool fullscreen;

  @override
  State<_LiveMapCard> createState() => _LiveMapCardState();
}

class _LiveMapCardState extends State<_LiveMapCard> {
  static bool _conusDone = false;
  bool _conusDwellStarted = false;
  // Starts as web on web so the first frame never claims tiles are
  // unavailable there — the loader is the tile source, even before
  // its first tile lands.

  /// Smoothed follow center (Jeremy, Dec 18 — map blinking):
  /// Windows Wi-Fi GPS fixes jitter/jump, and recentering on every
  /// fix at poll rate made the map strobe. Recenter only on a real
  /// move (>25 m from the last center).
  ({double x, double y})? _followCenter;

  /// Operator pan/zoom (Jeremy, Dec 18 evening): mouse drag,
  /// pinch, and wheel move the home map. Null = automatic
  /// fit/follow/1:1 view. Panning turns FOLLOW off so the map
  /// stays where he put it; tapping FOLLOW back on recenters.
  FieldMapTransform? _userView;
  FieldMapTransform? _lastTransform;
  double _gestureStartScale = 1;
  Offset _gestureStartFocal = Offset.zero;
  FieldMapTransform? _gestureBase;
  bool _wasFollowing = false;

  void _applyZoom(Offset focal, double factor) {
    final base = _userView ?? _lastTransform;
    if (base == null) return;
    final newScale = (base.scale * factor).clamp(0.002, 20.0);
    final wx = base.toWorldX(focal.dx);
    final wy = base.toWorldY(focal.dy);
    setState(() {
      _userView = FieldMapTransform(
        scale: newScale,
        ox: focal.dx - wx * newScale,
        oy: focal.dy + wy * newScale,
      );
    });
    if (state.liveGpsFollow) state.setLiveGpsFollow(false);
  }

  AppState get state => widget.state;

  ({double x, double y})? _smoothedFollow() {
    final op = state.liveGpsFollow ? state.mapOperatorMeters : null;
    if (op == null) {
      _followCenter = null;
      return null;
    }
    final last = _followCenter;
    if (last == null) {
      _followCenter = op;
      return op;
    }
    final dx = op.x - last.x, dy = op.y - last.y;
    if (dx * dx + dy * dy > 25 * 25) _followCenter = op;
    return _followCenter;
  }

  /// The tile-native view scale (screen px per meter) for this
  /// map when 1:1 is on, else null. Shared by the range label, the
  /// map transform, and the pill label so all three agree on the
  /// scale in use. 1:1 is a SHARED preference on [AppState]
  /// (v0.29.5, default ON) — not local state — so it survives
  /// bottom-nav tab switches and full-map round trips.
  double? _compactOneToOneScale(Size size, List<math.Point<double>> pts) {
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

  /// The 1:1 pill label for the transform in use (v0.29.5): '1:1
  /// ON' only when the map is actually rendering at the tile-native
  /// scale, the stretch ('×N') when fitted/stretched, 'FIT' when
  /// there is no origin (no tiles to scale). Computed from the
  /// transform in use — the same scale the layer reports — so the
  /// label updates in the same frame as the toggle, with no
  /// one-frame lag behind the layer's status callback.
  String _scaleLabelText(
          {required bool oneToOneActive, required double renderScale}) =>
      oneToOneActive ? '1:1 ON' : '×${renderScale.toStringAsFixed(1)}';

  String _compactScaleLabel(
      FieldMapTransform tr, Size size, List<math.Point<double>> pts) {
    if (_compactOneToOneScale(size, pts) != null) return '1:1 ON';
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
      oneToOneActive: false,
      renderScale: tr.scale / tileNativeScalePxPerMeter(tileZoom, origin.lat),
    );
  }

  void _openFullMap(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('FIELD MAP')),
          body: TrackingScreen(state: state),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_conusDone && !_conusDwellStarted && state.liveOperatorFix != null) {
      _conusDwellStarted = true;
      Future.delayed(const Duration(seconds: 3), () {
        _conusDone = true;
        if (mounted) setState(() {});
      });
    }
    final nodes = state.effectiveNodes.values.toList();
    return Container(
      padding: widget.fullscreen ? EdgeInsets.zero : const EdgeInsets.all(14),
      decoration: widget.fullscreen
          ? const BoxDecoration(color: OutrideColors.missionBg)
          : BoxDecoration(
              color: OutrideColors.surface,
              border: Border.all(color: OutrideColors.border),
              borderRadius: BorderRadius.circular(22),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.fullscreen)
            Row(
              children: [
                Flexible(
                  child: Text('LIVE GPS MAP',
                      style: OutrideType.section(),
                      overflow: TextOverflow.ellipsis),
                ),
                IconButton(
                  tooltip: 'FULL FIELD MAP',
                  icon: const Icon(Icons.fullscreen,
                      color: OutrideColors.muted, size: 20),
                  onPressed: () => _openFullMap(context),
                ),
              ],
            ),
          if (!widget.fullscreen)
            // LIVE GPS toggle on its own wrapping row: title +
            // toggle + fullscreen icon do not fit one 360 px row in
            // the mono section type (89 px overflow, v0.29.2).
            Wrap(
              spacing: 4,
              runSpacing: 0,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  style: TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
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
                TextButton(
                  style: TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: state.mapOperatorPosition == null
                      ? null
                      : () => state.setLiveGpsFollow(!state.liveGpsFollow),
                  child: Text(state.liveGpsFollow ? 'FOLLOW ON' : 'FOLLOW OFF'),
                ),
              ],
            ),
          if (!widget.fullscreen) const SizedBox(height: 8),
          // The range label below is computed from this map's
          // actual transform (visible width / scale), not a fixed
          // number: the fit extent varies with node spread.
          LayoutBuilder(
            builder: (context, constraints) {
              final mapH = widget.mapHeight;
              final mapSize = Size(constraints.maxWidth, mapH);
              final mapPts = <math.Point<double>>[
                for (final n in nodes) math.Point(n.x, n.y),
                math.Point(state.defended.x, state.defended.y),
              ];
              final mapTrack = state.track;
              if (mapTrack != null) {
                mapPts.add(math.Point(mapTrack.x, mapTrack.y));
              }
              for (final mapFetch in fetchMarkersForState(state)) {
                final dx = mapFetch.x - state.defended.x;
                final dy = mapFetch.y - state.defended.y;
                if (dx * dx + dy * dy <= 5000 * 5000) {
                  mapPts.add(math.Point(mapFetch.x, mapFetch.y));
                }
              }
              final mapFit = FieldMapTransform.fit(mapSize, mapPts, zoom: 1.0);
              // Visible width in meters, rounded sensibly. When
              // 1:1 is on the map is at the tile-native scale, so
              // the range comes from that scale, not the fit.
              final rangeM = mapSize.width /
                  (_compactOneToOneScale(mapSize, mapPts) ?? mapFit.scale);
              final rangeText = rangeM >= 1000
                  ? 'RANGE ≈ ${(rangeM / 1000).toStringAsFixed(1)} KM'
                  : 'RANGE ≈ ${rangeM.toStringAsFixed(0)} M';
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Listener(
                    onPointerSignal: (event) {
                      if (widget.fullscreen &&
                          _conusDone &&
                          event is PointerScrollEvent) {
                        _applyZoom(event.localPosition,
                            math.exp(-event.scrollDelta.dy * 0.0015));
                      }
                    },
                    child: GestureDetector(
                    // Drag/pinch move the map (Jeremy, Dec 18
                    // evening). Fullscreen/home map: a tap must not
                    // push the Field Map route over the glass dock.
                    onTap:
                        widget.fullscreen ? null : () => _openFullMap(context),
                    onScaleStart: (d) {
                      if (!widget.fullscreen || !_conusDone) return;
                      _gestureBase = _userView ?? _lastTransform;
                      _gestureStartScale = _gestureBase?.scale ?? 1;
                      _gestureStartFocal = d.localFocalPoint;
                    },
                    onScaleUpdate: (d) {
                      if (!widget.fullscreen || !_conusDone) return;
                      final base = _gestureBase;
                      if (base == null) return;
                      final newScale =
                          (_gestureStartScale * d.scale).clamp(0.002, 20.0);
                      final wx = base.toWorldX(_gestureStartFocal.dx);
                      final wy = base.toWorldY(_gestureStartFocal.dy);
                      setState(() {
                        _userView = FieldMapTransform(
                          scale: newScale,
                          ox: d.localFocalPoint.dx - wx * newScale,
                          oy: d.localFocalPoint.dy + wy * newScale,
                        );
                      });
                      if (state.liveGpsFollow) {
                        state.setLiveGpsFollow(false);
                      }
                    },
                    child: SizedBox(
                      height: mapH,
                      width: double.infinity,
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final size =
                              Size(constraints.maxWidth, constraints.maxHeight);
                          final pts = <math.Point<double>>[
                            for (final n in nodes) math.Point(n.x, n.y),
                            math.Point(state.defended.x, state.defended.y),
                          ];
                          final t = state.track;
                          if (t != null) pts.add(math.Point(t.x, t.y));
                          for (final fetch in fetchMarkersForState(state)) {
                            final dx = fetch.x - state.defended.x;
                            final dy = fetch.y - state.defended.y;
                            if (dx * dx + dy * dy <= 5000 * 5000) {
                              pts.add(math.Point(fetch.x, fetch.y));
                            }
                          }
                          final fit =
                              FieldMapTransform.fit(size, pts, zoom: 1.0);
                          final op = _smoothedFollow();
                          // 1:1 (v0.29.4): same center as the fit view, at
                          // the tile-native scale — crisp tiles. Follow
                          // still centers on the operator, at that scale.
                          final oneToOneScale =
                              _compactOneToOneScale(size, pts);
                          if (state.liveGpsFollow && !_wasFollowing) {
                            _userView = null;
                          }
                          _wasFollowing = state.liveGpsFollow;
                          final autoTr = oneToOneScale != null
                              ? FieldMapTransform.centered(
                                  size: size,
                                  centerX:
                                      op?.x ?? fit.toWorldX(size.width / 2),
                                  centerY:
                                      op?.y ?? fit.toWorldY(size.height / 2),
                                  scale: oneToOneScale,
                                )
                              : op != null
                                  ? FieldMapTransform.centered(
                                      size: size,
                                      centerX: op.x,
                                      centerY: op.y,
                                      scale: fit.scale,
                                    )
                                  : fit;
                          final tr = _userView ?? autoTr;
                          _lastTransform = tr;
                          final origin = state.displayOrigin;
                          return RepaintBoundary(
                              child: Stack(
                            children: [
                              Positioned.fill(
                                child: MapLibreBasemap(
                                  size: size,
                                  transform: tr,
                                  originLat: origin?.lat,
                                  originLon: origin?.lon,
                                  gpsLat: state.liveOperatorFix?.lat,
                                  gpsLon: state.liveOperatorFix?.lon,
                                  gpsAccuracyM: state.mapOperatorAccuracyM,
                                  // Main screen: whole-CONUS satellite
                                  // until a live fix lands, exact GPS
                                  // marked; then field view + follow.
                                  conus: !_conusDone,
                                ),
                              ),
                              if (origin != null && _conusDone)
                                CustomPaint(
                                  size: size,
                                  painter: TrackingMapPainter(
                                    transform: tr,
                                    nodes: nodes,
                                    disturbedPairs: state.disturbedPairs,
                                    defended: state.defended,
                                    track: state.track,
                                    shadow: state.shadow,
                                    showShadow: true,
                                    rti: state.rtiImage,
                                    showRti: true,
                                    operatorPos: state.mapOperatorMeters,
                                    operatorAccuracyM:
                                        state.mapOperatorAccuracyM,
                                    operatorLive: state.mapOperatorIsLive,
                                    fetchMarkers: fetchMarkersForState(state),
                                    meshLinks: meshLinksForState(
                                        state, fetchMarkersForState(state)),
                                  ),
                                ),
                              const Positioned(
                                left: 8,
                                top: 8,
                                child: Text('N',
                                    style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: OutrideColors.faint)),
                              ),
                              // 1:1 tile scale toggle (v0.29.5): crisp tiles
                              // at one tile pixel = one screen pixel. The
                              // label shows the TRUE state — '1:1 ON' only
                              // while the map is actually at the tile-native
                              // scale, the stretch ('×N') when fitted — never
                              // the bare '1:1' the v0.29.4 pill showed while
                              // stretched. The tap that opens the full map is
                              // on the ancestor GestureDetector; this button
                              // wins the tap arena, so tapping it toggles
                              // instead of opening the full map.
                              Positioned(
                                left: widget.fullscreen ? 14 : 4,
                                top: widget.fullscreen ? 70 : null,
                                bottom: widget.fullscreen ? null : 44,
                                child: TextButton(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    minimumSize: const Size(0, 28),
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    backgroundColor: oneToOneScale != null && _userView == null
                                        ? OutrideColors.purple.withAlpha(60)
                                        : OutrideColors.surface.withAlpha(220),
                                  ),
                                  onPressed: () {
                                    setState(() => _userView = null);
                                    state.setTileOneToOne(!state.tileOneToOne);
                                  },
                                  child: Text(
                                    _userView == null
                                        ? _compactScaleLabel(tr, size, pts)
                                        : '×${(tr.scale / (oneToOneScale ?? tr.scale)).toStringAsFixed(1)}',
                                    style:
                                        OutrideType.chip(OutrideColors.onDark),
                                  ),
                                ),
                              ),
                            ],
                          ));
                        },
                      ),
                    ),
                    ),
                  ),
                  if (!widget.fullscreen) const SizedBox(height: 10),
                  if (!widget.fullscreen)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: Text(rangeText,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 12, color: OutrideColors.faint)),
                        ),
                        Flexible(
                          child: Text(
                            state.track != null
                                ? 'TRACK ${state.track!.relation}'
                                : state.disturbedLinks.isNotEmpty
                                    ? '${state.disturbedLinks.length} UNCONFIRMED CONTACT(S)'
                                    : 'NO CONTACTS',
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.right,
                            style: const TextStyle(
                                fontSize: 12, color: OutrideColors.faint),
                          ),
                        ),
                      ],
                    ),
                ],
              );
            },
          ),
          if (!widget.fullscreen) ...[
            const SizedBox(height: 6),
            Text(
              _mapStatusLine(),
              style: OutrideType.section(10),
            ),
            const SizedBox(height: 4),
            const Text('TAP THE MAP FOR THE FULL FIELD MAP',
                style: TextStyle(fontSize: 12, color: OutrideColors.faint)),
          ],
        ],
      ),
    );
  }

  /// One-line map status: where YOU are (live GPS / simulated /
  /// denied fallback) and what tiles are rendering. On web the
  /// tiles come from the live loader (v0.29.3) — packs are not
  /// available on web, but the map is no longer grid-only there.
  String _mapStatusLine() {
    final op = state.mapOperatorPosition;
    final String you;
    if (state.mapOperatorIsLive) {
      final acc = state.mapOperatorAccuracyM;
      you = 'YOU: LIVE GPS${acc != null ? ' ±${acc.toStringAsFixed(0)} M' : ''}'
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
    // A source name is shown only once at least one tile is
    // actually painted — a covering source with zero tiles loaded
    // (offline web, or a pack whose tiles all failed to decode)
    // reads as no tiles, not as a map that is there. The render
    // scale rides along: 1:1 at the tile-native scale, ×N
    // stretched otherwise (v0.29.4).
    final tiles =
        'MAPLIBRE ${basemapKind.value == BasemapKind.satellite ? 'SAT' : 'TOPO'} · ${MapLibreOffline.instance.label}';
    return '$you · $tiles';
  }
}

class _ScopeNote extends StatelessWidget {
  const _ScopeNote();

  @override
  Widget build(BuildContext context) {
    return OutridePanel(
      child: Text(
        'SCOPE — WITH 2 RADIOS THIS IS A SINGLE-LINK TRIPWIRE: CROSSING ALERTS '
        'PLUS A CRUDE SIZE ESTIMATE (S/M/L) FROM THE DIP. TYPE, HEADING, SPEED '
        'AND POSITION NEED 3+ MESH NODES; THOSE READOUTS UNLOCK AS RADIOS JOIN. '
        'SIZE AND AI LABELS ARE HEURISTIC ESTIMATES, NOT IDENTIFICATION.',
        style: OutrideType.section(10).copyWith(height: 1.6),
      ),
    );
  }
}
