import 'package:flutter/material.dart';

/// RuView-inspired observatory theme: near-black background, floating
/// glass panels, monospace technical type, glowing accents.
/// Dark only — there is intentionally no light theme.

/// Mock visual language (outride-ui-mock.html, Draco: "That UI looks
/// amazing"): bg #060809, surface #0b0f14, surface-2 #131a22, line
/// #26313d, ink #f2eefc, dim #b3aad4, faint #7e76a3, purple #a78bfa /
/// strong #8b5cf6 / deep #4c1d95, clear #4ade80, possible #fbbf24,
/// track #f87171, radius 16px.
class OutrideColors {
  static const background = Color(0xFF060809); // near-black
  static const surface = Color(0xFF0B0F14); // floating panel
  static const surface2 = Color(0xFF131A22); // inputs, wells
  static const border = Color(0xFF26313D); // hairline panel borders

  static const green = Color(0xFF4ADE80); // ok / present / clear
  static const red = Color(0xFFF87171); // alert values
  static const amber = Color(0xFFFBBF24); // warning / detected
  static const orange = Color(0xFFFB923C); // accent
  static const blue = Color(0xFF60A5FA); // signal values / links
  static const cyan = Color(0xFF22D3EE); // legacy accent (kept for compat)
  static const purple = Color(0xFFA78BFA); // scan actions
  static const purpleStrong = Color(0xFF8B5CF6); // mock strong purple
  static const purpleDeep = Color(0xFF4C1D95); // mock deep purple (pills)
  /// Single live/primary accent (v0.30.0 refinement, Jeremy's pick
  /// 2026-11-25): warm amber #F3BF3E (Sentry's range). ONE named
  /// constant: swapping the accent is a one-line change here, and
  /// every primary/selected use reads it. The accent appears ONLY
  /// as the filled primary button and the selected-tab treatment;
  /// everything else is grey/white/green, and green/red/amber
  /// status colours stay status-only. Amber is also the
  /// degraded/elevated status colour, so the two roles are kept
  /// apart by context: accent = filled button / selected tab,
  /// status amber = dots, text and bars on the affected row only.
  /// Dark theme is non-negotiable; purple is no longer a constraint.
  static const accent = Color(0xFFF3BF3E);
  static const muted = Color(0xFF8A94A6); // secondary labels
  /// Mock dim ink: secondary text on the mock screens.
  static const dim = Color(0xFFB3AAD4);

  /// Mock faint ink: captions, legends, count lines.
  static const faint = Color(0xFF7E76A3);

  static const onDark = Color(0xFFF2EEFC); // primary text (mock ink)

  // Obsidian-style Windows shell (Jeremy, Dec 17 2026): charcoal
  // workspace, slightly lighter sidebar/ribbon, purple accent.
  // Windows only; Android keeps the palette above untouched.
  static const obsidianBg = Color(0xFF1E1E1E);
  static const obsidianSidebar = Color(0xFF262626);
  static const obsidianRibbon = Color(0xFF232323);
  static const obsidianPanel = Color(0xFF2A2A2A);
  static const obsidianBorder = Color(0xFF363636);
  static const obsidianText = Color(0xFFDADADA);
  static const obsidianMuted = Color(0xFF999999);
  static const obsidianAccent = Color(0xFFA882FF);
  static const obsidianAccentStrong = Color(0xFF7C3AED);
  // Android mission-control (Drone Forge-inspired, original):
  static const missionBg = Color(0xFF05080B);
  static const missionPanel = Color(0xFF0D1218);
  static const missionPanel2 = Color(0xFF131B23);
  static const missionBorder = Color(0xFF22313D);
  static const missionAccent = Color(0xFF22D3EE);
  static const missionMuted = Color(0xFF8FA3B0);
}

/// Monospace technical typography, RuView style.
class OutrideType {
  static const String mono = 'JetBrainsMono';

  /// Letterspaced section header, e.g. "VITAL SIGNS".
  static TextStyle section([double size = 11]) => TextStyle(
        fontFamily: mono,
        fontSize: size,
        letterSpacing: 2.4,
        color: OutrideColors.dim,
        fontWeight: FontWeight.w500,
      );

  /// Big numeric readout, e.g. "121".
  static TextStyle readout(double size, Color color) => TextStyle(
        fontFamily: mono,
        fontSize: size,
        fontWeight: FontWeight.w700,
        color: color,
        letterSpacing: 0.5,
      );

  static TextStyle rowLabel() => const TextStyle(
        fontFamily: mono,
        fontSize: 12,
        color: OutrideColors.muted,
        letterSpacing: 0.8,
      );

  static TextStyle rowValue(Color color) => TextStyle(
        fontFamily: mono,
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: color,
      );

  static TextStyle chip(Color color) => TextStyle(
        fontFamily: mono,
        fontSize: 11,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.6,
        color: color,
      );
}

/// Floating dark panel with a hairline border, RuView style.
class OutridePanel extends StatelessWidget {
  const OutridePanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.glow,
  });

  final Widget child;
  final EdgeInsets padding;

  /// Optional accent glow: tints the border and casts a soft outer
  /// shadow. Used for alert states (amber DETECTED, green CLEAR).
  final Color? glow;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        border: Border.all(color: glow ?? Theme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(16),
        boxShadow: glow == null
            ? null
            : [
                BoxShadow(
                  color: glow!.withAlpha(50),
                  blurRadius: 28,
                  spreadRadius: 1,
                ),
              ],
      ),
      padding: padding,
      child: child,
    );
  }
}

/// Glassy translucent panel (v0.30.1): a semi-transparent dark surface
/// over the near-black background, so the new screens read as glass
/// rather than solid panels. The fill is the surface colour at ~70-85%
/// opacity with a faint top-to-bottom gradient; [tint] colours the
/// fill, border and glow for per-card identity (e.g. the Radios &
/// Networks card is glass purple, sensor cards carry their own
/// colour). Never a solid opaque dark.
class OutrideGlassPanel extends StatelessWidget {
  const OutrideGlassPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.tint,
    this.tintedBorder = true,
  });

  final Widget child;
  final EdgeInsets padding;

  /// Identity colour. Null keeps the panel neutral dark glass.
  final Color? tint;

  /// Whether the border/glow follow [tint]. False keeps a neutral
  /// hairline border even when the tile inside is tinted.
  final bool tintedBorder;

  @override
  Widget build(BuildContext context) {
    const base = OutrideColors.surface;
    final top = tint == null
        ? base.withAlpha(110)
        : Color.alphaBlend(tint!.withAlpha(38), base.withAlpha(110));
    final bottom = tint == null
        ? base.withAlpha(72)
        : Color.alphaBlend(tint!.withAlpha(38), base.withAlpha(72));
    final borderColor = tint != null && tintedBorder
        ? tint!.withAlpha(140)
        : OutrideColors.border;
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [top, bottom],
        ),
        border: Border.all(color: borderColor),
        borderRadius: BorderRadius.circular(16),
        boxShadow: tint != null && tintedBorder
            ? [
                BoxShadow(
                  color: tint!.withAlpha(36),
                  blurRadius: 22,
                  spreadRadius: 1,
                ),
              ]
            : null,
      ),
      padding: padding,
      child: child,
    );
  }
}

/// Outlined pill chip, e.g. "INBOUND", "SIZE M".
class OutrideChip extends StatelessWidget {
  const OutrideChip({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withAlpha(24),
        border: Border.all(color: color.withAlpha(160)),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, color: color, size: 14),
            const SizedBox(width: 6),
          ],
          Text(label, style: OutrideType.chip(color)),
        ],
      ),
    );
  }
}

/// The one button style in the app: FILLED warm amber, dark text
/// (v0.30.0 refinement, Jeremy's pick 2026-11-25 — the accent's
/// filled-button role; the mockup's RUN DIAGNOSTIC button is the
/// model). This supersedes the old transparent-purple rule: the
/// global [ElevatedButton] theme below uses [primary], so every
/// primary action in the app — START/STOP included — gets this style
/// with no per-screen styling. [outline] is the border-only sibling
/// for secondary actions (mute, hunt): grey/white, never purple.
class OutrideButtons {
  static ButtonStyle primaryFor(
          {bool windowsHub = false, bool androidMission = false}) =>
      ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? OutrideColors.muted.withAlpha(16)
                : (androidMission
                    ? OutrideColors.missionAccent
                    : windowsHub
                        ? OutrideColors.obsidianAccentStrong
                        : OutrideColors.accent)),
        foregroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled)
                ? OutrideColors.muted
                : (windowsHub ? Colors.white : OutrideColors.background)),
        side: WidgetStateProperty.resolveWith((states) => BorderSide(
            color: states.contains(WidgetState.disabled)
                ? OutrideColors.muted.withAlpha(60)
                : (androidMission
                    ? OutrideColors.missionAccent
                    : windowsHub
                        ? OutrideColors.obsidianAccentStrong
                        : OutrideColors.accent))),
        shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
        padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: 22, vertical: 12)),
        textStyle: WidgetStateProperty.all(const TextStyle(
          fontFamily: OutrideType.mono,
          fontWeight: FontWeight.w700,
          letterSpacing: 1.5,
          fontSize: 13,
        )),
      );

  static ButtonStyle get primary => primaryFor();

  /// Border-only sibling of [primary]: onDark text and a hairline
  /// border, fully transparent fill.
  static ButtonStyle get outline => ButtonStyle(
        backgroundColor: WidgetStateProperty.all(Colors.transparent),
        foregroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled)
                ? OutrideColors.muted
                : OutrideColors.onDark),
        side: WidgetStateProperty.resolveWith((states) => BorderSide(
            color: states.contains(WidgetState.disabled)
                ? OutrideColors.muted.withAlpha(60)
                : OutrideColors.border)),
        shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
        padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: 22, vertical: 12)),
        textStyle: WidgetStateProperty.all(const TextStyle(
          fontFamily: OutrideType.mono,
          fontWeight: FontWeight.w700,
          letterSpacing: 1.5,
          fontSize: 13,
        )),
      );
}

/// Small floating + / − / 1:1 zoom controls for the 3D views.
class OutrideZoomControls extends StatelessWidget {
  const OutrideZoomControls({
    super.key,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onReset,
    this.resetLabel = '1:1',
    this.resetActive = false,
  });

  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onReset;

  /// Label for the reset button — '1:1' for the 3D views (the
  /// historical default), the true render state ('1:1 ON' / '×N' /
  /// 'FIT') on the Field Map (v0.29.5).
  final String resetLabel;

  /// Whether the reset button is in its active state (the map is
  /// at 1:1): highlighted so the state is visible, not just the
  /// label (v0.29.5). False everywhere else.
  final bool resetActive;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: OutrideColors.surface.withAlpha(220),
        border: Border.all(color: OutrideColors.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _btn(context, '+', onZoomIn),
          _btn(context, '−', onZoomOut),
          _btn(context, resetLabel, onReset, active: resetActive),
        ],
      ),
    );
  }

  Widget _btn(BuildContext context, String label, VoidCallback onTap,
      {bool active = false}) {
    final child = InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Text(label, style: OutrideType.chip(OutrideColors.onDark)),
      ),
    );
    if (!active) return child;
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.secondary.withAlpha(60),
        borderRadius: BorderRadius.circular(8),
      ),
      child: child,
    );
  }
}

ThemeData buildDarkTheme(
    {bool windowsHub = false, bool androidMission = false}) {
  final accent = androidMission
      ? OutrideColors.missionAccent
      : windowsHub
          ? OutrideColors.obsidianAccent
          : OutrideColors.accent;
  final base = ThemeData.dark(useMaterial3: true);
  return base.copyWith(
    colorScheme: ColorScheme.dark(
      primary: OutrideColors.blue,
      secondary: androidMission
          ? OutrideColors.missionAccent
          : windowsHub
              ? OutrideColors.obsidianAccent
              : OutrideColors.amber,
      surface: androidMission
          ? OutrideColors.missionPanel
          : windowsHub
              ? OutrideColors.obsidianSidebar
              : OutrideColors.surface,
      error: OutrideColors.red,
      onPrimary: Colors.black,
      onSecondary: Colors.black,
      onSurface: OutrideColors.onDark,
    ),
    scaffoldBackgroundColor: androidMission
        ? OutrideColors.missionBg
        : windowsHub
            ? OutrideColors.obsidianBg
            : OutrideColors.background,
    cardColor: androidMission
        ? OutrideColors.missionPanel
        : windowsHub
            ? OutrideColors.obsidianPanel
            : OutrideColors.surface,
    dividerColor: androidMission
        ? OutrideColors.missionBorder
        : windowsHub
            ? OutrideColors.obsidianBorder
            : OutrideColors.border,
    appBarTheme: AppBarTheme(
      backgroundColor:
          windowsHub ? OutrideColors.obsidianSidebar : OutrideColors.background,
      foregroundColor: OutrideColors.onDark,
      elevation: 0,
      titleTextStyle: OutrideType.section(15).copyWith(
        color: OutrideColors.onDark,
        letterSpacing: 4,
        fontWeight: FontWeight.w700,
      ),
    ),
    bottomNavigationBarTheme: BottomNavigationBarThemeData(
      // 3 buttons, 60px; selected tab is the warm-amber accent
      // (2026-11-25 direction), unselected tabs stay muted grey.
      backgroundColor:
          androidMission ? OutrideColors.missionPanel : const Color(0xFF0B0F14),
      selectedItemColor: accent,
      unselectedItemColor: OutrideColors.muted,
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: OutrideColors.background,
      selectedIconTheme: IconThemeData(color: accent),
      selectedLabelTextStyle: TextStyle(color: accent),
      unselectedIconTheme: const IconThemeData(color: OutrideColors.muted),
      unselectedLabelTextStyle: const TextStyle(color: OutrideColors.muted),
    ),
    switchTheme: SwitchThemeData(
      // Switch: green track when on (on/active is a status),
      // grey track when off. Amber is never used here — the accent
      // appears only as the filled primary button and the
      // selected tab.
      thumbColor: WidgetStateProperty.resolveWith(
        (s) =>
            s.contains(WidgetState.selected) ? Colors.white : OutrideColors.dim,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected)
            ? OutrideColors.green
            : OutrideColors.surface2,
      ),
    ),
    sliderTheme: base.sliderTheme.copyWith(
      activeTrackColor: OutrideColors.blue,
      inactiveTrackColor: OutrideColors.surface2,
      thumbColor: OutrideColors.blue,
      overlayColor: OutrideColors.blue.withAlpha(40),
      valueIndicatorColor: OutrideColors.surface2,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: OutrideColors.surface2,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: OutrideColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: OutrideColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: OutrideColors.blue),
      ),
      labelStyle: const TextStyle(
          color: OutrideColors.muted,
          fontFamily: OutrideType.mono,
          fontSize: 12),
      hintStyle: const TextStyle(
          color: OutrideColors.muted,
          fontFamily: OutrideType.mono,
          fontSize: 12),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      // One style for every primary action: filled warm amber,
      // dark text (see OutrideButtons).
      style: OutrideButtons.primaryFor(
          windowsHub: windowsHub, androidMission: androidMission),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: OutrideColors.blue,
        textStyle: const TextStyle(
          fontFamily: OutrideType.mono,
          fontSize: 12,
          letterSpacing: 1.2,
        ),
      ),
    ),
    textTheme: base.textTheme.apply(
      bodyColor: OutrideColors.onDark,
      displayColor: OutrideColors.onDark,
    ),
  );
}
