/// Chat autopilot — the quiet layer under the harness.
///
/// A separate service, NOT part of the chat UI. It manages a small
/// namespace of HIDDEN settings the user never sees (operational
/// tuning only), recognizes what machine the app runs on, and keeps
/// the integration inventory the harness reports — all by reusing
/// what the tree already has. It never touches detection authority,
/// never touches alerts, and never touches a user-facing setting
/// the operator already set: its namespace is a separate class with
/// only its own fields, so there is no code path from here to
/// AppSettings at all.
///
/// Two honesty rules, enforced by construction:
///  (a) every hidden-setting change is LOGGED with a reason
///      ([AutopilotLogEntry], persisted as JSONL by the harness
///      store), so the tuning stays auditable even though it is
///      never shown in the UI;
///  (b) the chat can REPORT what the autopilot did ("what did you
///      change?") through [recentReport], but the tuning itself is
///      automatic.
///
/// The full AI-managed settings list and bounds live in
/// [AutopilotSettings]; the scope note (docs/chat-harness.md)
/// repeats them.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'chat_harness.dart';
import 'phone_tier.dart';

/// What machine the app is running on, as detected — never guessed.
///
/// Sources, in order (all reused, nothing invented):
///  - OS: [defaultTargetPlatform] (Android / Windows / other).
///    There is no device-info plugin in the tree, so the specific
///    Android device model is NOT identifiable here — it is
///    recorded as unknown and the profile falls back to safe
///    defaults for it, never a guessed model.
///  - Tier: [PhoneTier] evaluated by the app (see AppState.phoneTier
///    — mesh/SDR/serial attached or configured, else phone-only).
///  - Voice: mic/speaker availability is PROVEN, never assumed —
///    the page reports a successful speech-to-text init and a
///    successful TTS speak into [reportVoice]; until proven, both
///    read unavailable (fail-safe).
class MachineProfile {
  MachineProfile({
    required this.osLabel,
    required this.identified,
    required this.phoneTierActive,
    required this.unavailableSources,
    this.micProven = false,
    this.speakerProven = false,
    this.notes = const [],
  });

  /// Detect from the live tier. [phoneTierActive] and
  /// [unavailableSources] come from the app's own
  /// [PhoneTier.evaluate] result (AppState.phoneTier).
  factory MachineProfile.detect({
    required bool phoneTierActive,
    required List<String> unavailableSources,
  }) {
    final platform = defaultTargetPlatform;
    final osLabel = switch (platform) {
      TargetPlatform.android => 'Android',
      TargetPlatform.windows => 'Windows',
      TargetPlatform.iOS => 'iOS',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.linux => 'Linux',
      TargetPlatform.fuchsia => 'Fuchsia',
    };
    final identified = platform == TargetPlatform.android ||
        platform == TargetPlatform.windows;
    final notes = <String>[
      if (!identified)
        'Machine type not identifiable here — safe defaults, '
            'nothing guessed.',
      if (platform == TargetPlatform.android)
        'Android device model is not identifiable in-tree (no '
            'device-info plugin) — tier and OS only, no model guess.',
    ];
    return MachineProfile(
      osLabel: osLabel,
      identified: identified,
      phoneTierActive: phoneTierActive,
      unavailableSources: List.of(unavailableSources),
      notes: notes,
    );
  }

  /// 'Android' | 'Windows' | 'iOS' | … | 'Unknown OS' is never
  /// produced — an unidentified platform still reports its real
  /// [defaultTargetPlatform] label plus identified=false.
  final String osLabel;

  /// True only for Android/Windows, the two platforms this app
  /// ships (APK + Windows exe). Anything else is unidentified and
  /// gets safe defaults.
  final bool identified;
  final bool phoneTierActive;
  final List<String> unavailableSources;
  final bool micProven;
  final bool speakerProven;
  final List<String> notes;

  MachineProfile copyWith({bool? micProven, bool? speakerProven}) =>
      MachineProfile(
        osLabel: osLabel,
        identified: identified,
        phoneTierActive: phoneTierActive,
        unavailableSources: unavailableSources,
        micProven: micProven ?? this.micProven,
        speakerProven: speakerProven ?? this.speakerProven,
        notes: notes,
      );

  /// Receive-only enforcement: the harness never transmits to
  /// disrupt on ANY machine; on phone-tier machines the voice path
  /// is also listen-only for the tripwire (the phone tier is
  /// receive-only by construction — see phone_tier.dart).
  bool get receiveOnlyEnforced => true;

  String get summary {
    final parts = <String>[
      'Machine: $osLabel'
          '${identified ? '' : ' (unidentified — safe defaults)'}',
      phoneTierActive ? 'Tier: PHONE-ONLY' : 'Tier: HARDWARE',
      'Mic: ${micProven ? 'proven' : 'unproven'}',
      'Speaker: ${speakerProven ? 'proven' : 'unproven'}',
      if (unavailableSources.isNotEmpty)
        'Unavailable here: ${unavailableSources.join(', ')}',
      ...notes,
    ];
    return parts.join(' · ');
  }
}

/// The AI-managed hidden settings namespace. Operational tuning
/// ONLY — every field is one the autopilot itself consumes (its own
/// timers, its own retry/backoff, its own batching). No field here
/// can change what the tripwire detects, what the operator sees as
/// a setting, or whether an alert fires.
///
/// Bounds are hard clamps in the setters (a tuning rule can never
/// push a value outside them).
class AutopilotSettings {
  double _chatPollIntervalSecs = 1.0;
  double _discoveryRescanSecs = 120;
  double _voiceListenTimeoutSecs = 30;
  double _retryBackoffSecs = 5;
  int _statusBatchSize = 5;
  int _auditLogMaxEntries = 1000;
  double _pollSlowdownFactor = 1.0;

  /// How often the chat page refreshes its status snapshot.
  /// 0.5–5.0 s. Faster while movement is active, slower while quiet.
  double get chatPollIntervalSecs => _chatPollIntervalSecs;
  set chatPollIntervalSecs(double v) =>
      _chatPollIntervalSecs = v.clamp(0.5, 5.0);

  /// How often the harness re-reads the integration inventory
  /// (auto-pickup check). 30–600 s. More often while nothing is
  /// live yet, less often once integrations are up.
  double get discoveryRescanSecs => _discoveryRescanSecs;
  set discoveryRescanSecs(double v) =>
      _discoveryRescanSecs = v.clamp(30.0, 600.0);

  /// Speech-to-text listen window per mic tap. 10–60 s.
  double get voiceListenTimeoutSecs => _voiceListenTimeoutSecs;
  set voiceListenTimeoutSecs(double v) =>
      _voiceListenTimeoutSecs = v.clamp(10.0, 60.0);

  /// Backoff between failed voice-init / failed-action retries.
  /// 1–30 s.
  double get retryBackoffSecs => _retryBackoffSecs;
  set retryBackoffSecs(double v) => _retryBackoffSecs = v.clamp(1.0, 30.0);

  /// Max events summarized in one status reply. 1–10.
  int get statusBatchSize => _statusBatchSize;
  set statusBatchSize(int v) => _statusBatchSize = v.clamp(1, 10);

  /// Autopilot audit-log rotation bound (entries kept). 100–5000.
  int get auditLogMaxEntries => _auditLogMaxEntries;
  set auditLogMaxEntries(int v) => _auditLogMaxEntries = v.clamp(100, 5000);

  /// Multiplier the autopilot applies to its OWN timers on
  /// constrained machines (phone tier). 1.0–2.0. This is the
  /// autopilot's polling-cadence tuning — it never touches
  /// AppSettings.pollInterval, the operator's setting.
  double get pollSlowdownFactor => _pollSlowdownFactor;
  set pollSlowdownFactor(double v) => _pollSlowdownFactor = v.clamp(1.0, 2.0);

  /// Effective chat poll interval after the slowdown.
  double get effectiveChatPollIntervalSecs =>
      _chatPollIntervalSecs * _pollSlowdownFactor;

  Map<String, dynamic> toJson() => {
        'chatPollIntervalSecs': _chatPollIntervalSecs,
        'discoveryRescanSecs': _discoveryRescanSecs,
        'voiceListenTimeoutSecs': _voiceListenTimeoutSecs,
        'retryBackoffSecs': _retryBackoffSecs,
        'statusBatchSize': _statusBatchSize,
        'auditLogMaxEntries': _auditLogMaxEntries,
        'pollSlowdownFactor': _pollSlowdownFactor,
      };

  String summary() => 'Autopilot (hidden, AI-managed): status refresh '
      '${effectiveChatPollIntervalSecs.toStringAsFixed(1)}s · '
      'integration rescan ${_discoveryRescanSecs.toStringAsFixed(0)}s · '
      'voice listen ${_voiceListenTimeoutSecs.toStringAsFixed(0)}s · '
      'retry backoff ${_retryBackoffSecs.toStringAsFixed(0)}s · '
      'status batch $_statusBatchSize · audit log keeps $_auditLogMaxEntries.';
}

/// The autopilot itself: deterministic tuning rules over the live
/// picture, applied to [settings], every change logged with a
/// reason. No learning, no model inference here — rules over
/// observed counts, so the behaviour is auditable line by line.
class ChatAutopilot {
  ChatAutopilot({
    required this.profile,
    this.store,
  });

  MachineProfile profile;

  /// File audit sink, set by the page once the store loads (the
  /// store resolves its directory asynchronously). Null in tests.
  ChatHarnessStore? store;
  final AutopilotSettings settings = AutopilotSettings();

  /// Recent audit entries, newest last, capped in memory.
  final List<AutopilotLogEntry> recent = [];

  static const int _maxRecentInMemory = 200;

  void _log(String setting, String oldValue, String newValue, String reason) {
    final entry = AutopilotLogEntry(
      timestamp: DateTime.now(),
      setting: setting,
      oldValue: oldValue,
      newValue: newValue,
      reason: reason,
    );
    recent.add(entry);
    if (recent.length > _maxRecentInMemory) {
      recent.removeRange(0, recent.length - _maxRecentInMemory);
    }
    // Fire-and-forget file audit: a logging failure must never
    // break tuning. Errors are swallowed here by design.
    unawaited(store?.appendAutopilotEntry(entry).catchError((_) {}));
  }

  void _set<T>(
    String setting,
    T Function() read,
    void Function(T value) write,
    T value,
    String reason,
  ) {
    final old = read();
    if (old == value) return;
    write(value);
    _log(setting, '$old', '$value', reason);
  }

  /// Evaluate the live picture and tune. Call on page open, on a
  /// 30 s timer, and after any chat-driven change. Returns the
  /// changes made (empty when already optimal). Pure rules:
  ///  - movement active -> fresher status (0.5 s), bigger status
  ///    batch (10); quiet / not monitoring -> 2.0 s, batch 5;
  ///  - phone tier -> slow down own timers (x1.5), longer retry
  ///    backoff (10 s), smaller audit log (500);
  ///  - hardware tier -> full-rate timers, backoff 5 s, audit
  ///    log 1000;
  ///  - rescan target is computed ONCE per call: no integrations
  ///    live -> 60 s (pick a plugged-in radio up quickly);
  ///    otherwise phone tier -> 300 s, hardware -> 120 s.
  List<AutopilotLogEntry> evaluate({
    required bool polling,
    required int disturbedLinks,
    required int driverCount,
  }) {
    final before = recent.length;
    if (polling && disturbedLinks > 0) {
      _set<double>(
        'chatPollIntervalSecs',
        () => settings.chatPollIntervalSecs,
        (v) => settings.chatPollIntervalSecs = v,
        0.5,
        'movement active — fresher status',
      );
    } else {
      _set<double>(
        'chatPollIntervalSecs',
        () => settings.chatPollIntervalSecs,
        (v) => settings.chatPollIntervalSecs = v,
        2.0,
        polling ? 'quiet — slower status refresh' : 'not monitoring',
      );
    }
    if (profile.phoneTierActive) {
      _set<double>(
        'pollSlowdownFactor',
        () => settings.pollSlowdownFactor,
        (v) => settings.pollSlowdownFactor = v,
        1.5,
        'phone-only tier — save battery on own timers',
      );
      _set<double>(
        'retryBackoffSecs',
        () => settings.retryBackoffSecs,
        (v) => settings.retryBackoffSecs = v,
        10,
        'phone-only tier — back off longer between retries',
      );
      _set<int>(
        'auditLogMaxEntries',
        () => settings.auditLogMaxEntries,
        (v) => settings.auditLogMaxEntries = v,
        500,
        'phone-only tier — smaller audit log',
      );
    } else {
      _set<double>(
        'pollSlowdownFactor',
        () => settings.pollSlowdownFactor,
        (v) => settings.pollSlowdownFactor = v,
        1.0,
        'hardware tier — full-rate own timers',
      );
      _set<double>(
        'retryBackoffSecs',
        () => settings.retryBackoffSecs,
        (v) => settings.retryBackoffSecs = v,
        5,
        'hardware tier — normal retry backoff',
      );
      _set<int>(
        'auditLogMaxEntries',
        () => settings.auditLogMaxEntries,
        (v) => settings.auditLogMaxEntries = v,
        1000,
        'hardware tier — full audit log',
      );
    }
    // One rescan target per call, computed once: no integrations
    // live wins over the phone-tier cadence (a plugged-in radio
    // should be picked up quickly), otherwise phone tier rescans
    // rarely and hardware rescans on the normal cadence. The old
    // code set 300 then immediately 60 and logged both; the 300
    // never took effect.
    final rescanTarget = driverCount == 0
        ? 60.0
        : (profile.phoneTierActive ? 300.0 : 120.0);
    final rescanReason = driverCount == 0
        ? 'no integrations live — look for new ones more often'
        : (profile.phoneTierActive
            ? 'phone-only tier — rare integration rescan'
            : 'integrations live — normal rescan');
    _set<double>(
      'discoveryRescanSecs',
      () => settings.discoveryRescanSecs,
      (v) => settings.discoveryRescanSecs = v,
      rescanTarget,
      rescanReason,
    );
    // Status batch follows the picture: more going on, more shown.
    _set<int>(
      'statusBatchSize',
      () => settings.statusBatchSize,
      (v) => settings.statusBatchSize = v,
      polling && disturbedLinks > 0 ? 10 : 5,
      polling && disturbedLinks > 0
          ? 'movement active — show more in status'
          : 'quiet — smaller status batch',
    );
    return recent.sublist(before);
  }

  /// Report a proven voice capability into the profile (the page
  /// calls this after a successful STT init / TTS speak). A failed
  /// proof leaves the flag false and is logged.
  void reportVoice({bool? micProven, bool? speakerProven}) {
    final beforeMic = profile.micProven;
    final beforeSpeaker = profile.speakerProven;
    profile = profile.copyWith(
      micProven: micProven ?? profile.micProven,
      speakerProven: speakerProven ?? profile.speakerProven,
    );
    if (micProven != null && micProven != beforeMic) {
      _log(
        'machine.micProven',
        '$beforeMic',
        '$micProven',
        micProven
            ? 'speech recognition initialized on this machine'
            : 'speech recognition unavailable on this machine',
      );
    }
    if (speakerProven != null && speakerProven != beforeSpeaker) {
      _log(
        'machine.speakerProven',
        '$beforeSpeaker',
        '$speakerProven',
        speakerProven
            ? 'spoken reply played on this machine'
            : 'spoken reply failed on this machine',
      );
    }
  }

  /// What the autopilot did, for "what did you change?" — the last
  /// five audit entries plus the current hidden values. Plain text,
  /// no hidden state: if nothing was ever tuned, it says so.
  String recentReport() {
    final buf = StringBuffer();
    if (recent.isEmpty) {
      buf.write(
        'The autopilot hasn’t tuned anything yet — it only changes '
        'its own hidden settings (status refresh, rescan, backoff) '
        'when the picture changes, and it never touches detection, '
        'alerts, or your settings.',
      );
    } else {
      buf.write('Autopilot changes (most recent last):');
      // `recent` is newest-last: take the LAST five, not the first.
      final last = recent.length <= 5
          ? recent
          : recent.sublist(recent.length - 5);
      for (final e in last) {
        buf.write(
          '\n• ${e.setting}: ${e.oldValue} → ${e.newValue} (${e.reason})',
        );
      }
    }
    buf.write('\n${settings.summary()}');
    buf.write('\n${profile.summary}');
    return buf.toString();
  }
}
