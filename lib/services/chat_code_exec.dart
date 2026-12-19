/// Chat harness code execution — the `run_dart` interpreter.
///
/// Runs short Dart snippets the model wrote (schema: 1–8000 chars,
/// always confirmed first — see [JevActions.runDart]) through
/// dart_eval, against the bridged safe surface ONLY
/// ([ChatCodeBridge]). The bridge exposes the same setters the
/// UI calls, behind the same allowlist the Jev JSON path uses
/// ([chatSettingSpecs] + the threshold/detector ranges) — no raw
/// AppState mutation. Imports of `dart:io` / `dart:isolate` /
/// `dart:developer` / `dart:ffi` and of any package other than
/// the bridge are rejected up front; the remaining `dart:` stdlib
/// runs under dart_eval's default-deny permissions with no grants
/// (file / network / process denied — verified by test). There is no
/// path from a snippet to AppState, to a file, or to the network:
/// the bridge is the whole API.
///
/// The snippet itself runs in a WORKER ISOLATE
/// ([_codeExecWorker]) against a recording bridge
/// ([_RecordingChatCodeBridge]) backed by a plain-data copy of
/// the pre-run snapshot. It records its intended changes; the UI
/// isolate validates the count (at most [maxCodeExecChanges])
/// and applies them through the real bridge — which re-validates
/// every value — only after the worker returns. A snippet that
/// throws, times out, or records one invalid change applies
/// NOTHING. A tight loop is killed with the worker isolate, so
/// it cannot block the UI thread.
///
/// SCOPE (Jeremy's explicit informed decision, Dec 9 2026 —
/// recorded, not a gap): with FULL code-execution scope the Jev
/// hard guards do NOT bind `run_dart` output. The defensive-only
/// refusal for code lives in the model system prompt as an
/// instruction to the model (best-effort on the abliterated
/// model). What lives HERE — the backstop, "enhance, don't
/// break" — is the execution harness:
///   * compile first: a snippet that does not compile runs
///     nothing and changes nothing;
///   * snapshot before running: the bridge captures every
///     bridged value first, and ANY failure (parse, runtime,
///     timeout) restores that snapshot, so a throwing snippet
///     leaves state exactly as it found it;
///   * every run is LOGGED ([FileChatCodeExecLog],
///     `chat_code_exec_log.jsonl` — snippet, timestamp, outcome,
///     error) — never silent;
///   * changes are undoable where possible: a successful run is
///     a [ChatCommand] whose revert restores the pre-run
///     snapshot, so "undo" after a code run works like any other
///     undo;
///   * the bridge dies with the run: when the run ends the
///     executor invalidates the bridge, so a `Timer` /
///     `Future.delayed` callback the snippet scheduled cannot
///     mutate state afterwards, unlogged and past the rollback;
///   * a fault is a plain failure string, never a crash, never
///     corrupt state.
///
/// Honest limits (see docs/code-exec-scope.md):
///   * the 10 s timeout is a worker-isolate kill: the snippet
///     compiles and runs in a worker isolate ([_codeExecWorker])
///     against a recording bridge, so a tight synchronous loop
///     is killed with the isolate instead of blocking the UI
///     thread. The snippet never touches live state directly:
///     it records intended changes, the UI isolate validates
///     (cap: at most [maxCodeExecChanges] changes per run) and
///     applies them after the worker returns, through the real
///     bridge — which re-validates every value. A worker that
///     cannot start fails the run closed (retried once); there
///     is no inline fallback.
///   * the Qwen system prompt does not yet name this bridge API
///     (the Qwen branch owns the prompt); until it does, the
///     model cannot reliably address the bridge, and no live
///     snippet run has happened on device. Label:
///     integrated but untested live.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dart_eval/dart_eval.dart';
import 'package:dart_eval/dart_eval_bridge.dart';
import 'package:dart_eval/stdlib/core.dart';

import 'chat_harness.dart';

/// Library URI snippets import to reach the bridge. The executor
/// prepends this import when the snippet does not already carry it,
/// so the model only has to write the calls, not the import line.
const String chatBridgeLibraryUri = 'package:outride/chat_bridge.dart';

/// Short API reference for the bridge, kept next to the code it
/// describes (docs/code-exec-scope.md carries the long form; the
/// Qwen branch copies this into the system prompt when it wires
/// the prompt to the interpreter).
const String chatBridgeApiDoc = '''
Bridge API (import 'package:outride/chat_bridge.dart'):
  await setSetting('alerts_enabled', false);   // any chatSettingSpecs key
  await setDipThreshold(9.0);                  // 3..12 dB
  await setWifiDipThresholdDb(8.0);            // 3..12 dB
  await setConfirmPolls(3);                    // 1..5
  await setBaselineWindow(300);                // 30..600 s
  await setPollInterval(0.5);                  // 0.1..60 s
  await setAlertsEnabled(true);
  await setRadioEnabled(0, false);             // radio index, enabled
  startMonitoring(); stopMonitoring(); speakTest();
  dipThreshold() / wifiDipThresholdDb() / polling() / alertsEnabled()
  setting('fetch_voice_rate') / status()
''';

/// Maximum changes one snippet run may record. A run recording
/// more is rejected as a whole, nothing applied — the 10 s
/// timeout covers compile + run in the worker, not the apply
/// phase on the UI isolate, and the undo stack holds 20, so an
/// unbounded change list could freeze the UI for far longer than
/// 10 s and leave most changes un-undoable.
const int maxCodeExecChanges = 20;

/// The snippet-facing bridge surface: reads and writes a snippet
/// may call, nothing else. [ChatCodeBridge] is the live
/// implementation (UI isolate); [_RecordingChatCodeBridge] is
/// the worker-isolate implementation, backed by a snapshot copy
/// and recording intended changes instead of mutating state.
/// Both validate identically — the recording bridge validates
/// before recording, the live bridge re-validates on apply — so
/// a worker-side validation bypass cannot smuggle a bad value
/// past the apply phase.
/// Per-run bridge scope for skill-triggered code: the pack's
/// declared actions/settings, enforced in BOTH bridges (worker
/// recording bridge and live apply bridge). Null scope =
/// operator-initiated run, unscoped (Jeremy's FULL-scope
/// decision for non-skill use, unchanged). A skill pack with
/// settings: [] can therefore change NO setting through code,
/// exactly as its install review promised.
class ChatCodeScope {
  const ChatCodeScope({required this.actions, required this.settings});
  final Set<String> actions;
  final Set<String> settings;

  void check(String action, {String? setting}) {
    if (!actions.contains(action)) {
      throw ArgumentError(
          'skill scope: this pack did not declare $action — '
          'code cannot widen a pack\'s powers');
    }
    if (setting != null && !settings.contains(setting)) {
      throw ArgumentError(
          'skill scope: this pack did not declare setting '
          '$setting — code cannot widen a pack\'s powers');
    }
  }
}

abstract class ChatCodeBridgeApi {
  Future<void> setSetting(String key, Object? value);
  Future<void> setDipThreshold(double value);
  Future<void> setWifiDipThresholdDb(double value);
  Future<void> setConfirmPolls(int value);
  Future<void> setBaselineWindow(int value);
  Future<void> setPollInterval(double value);
  Future<void> setAlertsEnabled(bool value);
  Future<void> setRadioEnabled(int index, bool enabled);
  void startMonitoring();
  void stopMonitoring();
  void speakTest();
  double dipThreshold();
  double wifiDipThresholdDb();
  bool polling();
  bool alertsEnabled();
  Object? setting(String key);
  String status();
}

// ------------------------------------------------------------------
// Log
// ------------------------------------------------------------------

/// One code-exec log entry. Written as one JSON object per line.
class ChatCodeExecLogEntry {
  const ChatCodeExecLogEntry({
    required this.timestamp,
    required this.code,
    required this.outcome,
    this.error,
    required this.changed,
  });

  final DateTime timestamp;
  final String code;
  final String outcome;
  final String? error;
  final bool changed;

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp.toIso8601String(),
        'code': code,
        'outcome': outcome,
        if (error != null) 'error': error,
        'changed': changed,
      };

  factory ChatCodeExecLogEntry.fromJson(Map<String, dynamic> j) =>
      ChatCodeExecLogEntry(
        timestamp: DateTime.tryParse('${j['timestamp'] ?? ''}') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        code: '${j['code'] ?? ''}',
        outcome: '${j['outcome'] ?? ''}',
        error: j['error'] as String?,
        changed: j['changed'] == true,
      );
}

/// Sink a log entry goes to. Production wires the file log; tests
/// pass an in-memory collector. Never throws — a logging failure
/// must never fail the run it records.
typedef ChatCodeExecLogSink = Future<void> Function(
  Map<String, Object?> entry,
);

/// File-backed code-exec log (`chat_code_exec_log.jsonl` in the
/// app documents directory), following the [FileChatHarnessStore]
/// pattern exactly: append-only JSONL, a missing file means
/// "nothing recorded yet", reads degrade to empty and writes
/// degrade to silent no-ops on I/O failure.
class FileChatCodeExecLog {
  FileChatCodeExecLog(this.dir);

  final Directory dir;

  File get _file => File('${dir.path}/chat_code_exec_log.jsonl');

  Future<void> append(Map<String, Object?> entry) async {
    try {
      await _file.writeAsString(
        '${jsonEncode(entry)}\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  Future<List<ChatCodeExecLogEntry>> readEntries() async {
    try {
      if (!await _file.exists()) return [];
      final lines = await _file.readAsLines();
      final out = <ChatCodeExecLogEntry>[];
      for (final line in lines) {
        if (line.trim().isEmpty) continue;
        try {
          out.add(ChatCodeExecLogEntry.fromJson(
              jsonDecode(line) as Map<String, dynamic>));
        } catch (_) {
          // One corrupt line never kills the whole log.
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }
}

// ------------------------------------------------------------------
// Snapshot: the pre-run state a failed run (or an undo) restores.
// ------------------------------------------------------------------

/// Everything the bridge can change, captured before a run.
/// Covers the whole bridged surface — the allowlisted settings,
/// the thresholds/detector fields, monitoring state, and radio
/// enabled states — so a restore is a full rollback, not a
/// best-effort subset.
class ChatCodeSnapshot {
  const ChatCodeSnapshot({
    required this.settings,
    required this.dipThreshold,
    required this.wifiDipThresholdDb,
    required this.confirmPolls,
    required this.baselineWindow,
    required this.pollInterval,
    required this.polling,
    required this.radioEnabled,
  });

  final Map<String, Object?> settings;
  final double dipThreshold;
  final double wifiDipThresholdDb;
  final int confirmPolls;
  final int baselineWindow;
  final double pollInterval;
  final bool polling;
  final List<bool> radioEnabled;

  bool sameAs(ChatCodeSnapshot other) {
    if (dipThreshold != other.dipThreshold ||
        wifiDipThresholdDb != other.wifiDipThresholdDb ||
        confirmPolls != other.confirmPolls ||
        baselineWindow != other.baselineWindow ||
        pollInterval != other.pollInterval ||
        polling != other.polling ||
        radioEnabled.length != other.radioEnabled.length) {
      return false;
    }
    for (var i = 0; i < radioEnabled.length; i++) {
      if (radioEnabled[i] != other.radioEnabled[i]) return false;
    }
    if (settings.length != other.settings.length) return false;
    for (final e in settings.entries) {
      if (!other.settings.containsKey(e.key)) return false;
      if (other.settings[e.key] != e.value) return false;
    }
    return true;
  }
}

// ------------------------------------------------------------------
// Bridge: the ONLY surface a snippet can touch.
// ------------------------------------------------------------------

/// The safe surface a snippet runs against. Every method routes
/// through the [ChatActionSurface] — the same setters the UI calls
/// — and every mutating method validates its arguments against
/// the same ranges the Jev JSON path enforces, before applying
/// anything. There is no path from a snippet to AppState, to a
/// file, or to the network: the bridge is the whole API.
///
/// A bridge belongs to ONE run. When the run ends the executor
/// invalidates it ([invalidate]); every snippet-facing method
/// then throws, so a `Timer` / `Future.delayed` / isolate
/// callback scheduled by the snippet cannot mutate state after
/// the run returned — unlogged, un-undoable, past the rollback.
/// [snapshot] and [restore] are executor-facing, not
/// snippet-facing, and stay usable after invalidation: the
/// executor takes the post-run snapshot and performs the
/// failure rollback through them.
class ChatCodeBridge implements ChatCodeBridgeApi {
  ChatCodeBridge(this._surface, {this.scope});

  final ChatActionSurface _surface;

  /// Skill scope for this run, or null for operator runs.
  final ChatCodeScope? scope;

  void _checkScope(String action, {String? setting}) =>
      scope?.check(action, setting: setting);

  /// False once the run this bridge was created for has ended.
  bool _active = true;

  /// Called by the executor when the run ends. Not for snippets.
  void invalidate() => _active = false;

  void _checkActive() {
    if (!_active) throw StateError('code run finished');
  }

  // -- reads --

  @override
  double dipThreshold() {
    _checkActive();
    return _surface.dipThreshold;
  }

  @override
  double wifiDipThresholdDb() {
    _checkActive();
    return _surface.wifiDipThresholdDb;
  }

  @override
  bool polling() {
    _checkActive();
    return _surface.polling;
  }

  @override
  bool alertsEnabled() {
    _checkActive();
    return _surface.alertsEnabled;
  }

  /// Read one allowlisted setting. Unknown keys throw
  /// [ArgumentError] — there is no free-form field read.
  @override
  Object? setting(String key) {
    _checkActive();
    _validateSettingKey(key);
    return _surface.readSetting(key);
  }

  /// One-line status for snippets that want to read state before
  /// deciding: monitoring, thresholds, alerts, radio count.
  @override
  String status() {
    _checkActive();
    final s = _surface.statusSnapshot();
    return 'Monitoring: ${s.polling ? 'STARTED' : 'STOPPED'} '
        '(${s.simulatedMode ? 'SIMULATED' : 'LIVE'}) · '
        'RF threshold ${_fmtDb(_surface.dipThreshold)} dB · '
        'Wi-Fi threshold ${_fmtDb(_surface.wifiDipThresholdDb)} dB · '
        'alerts ${_surface.alertsEnabled ? 'on' : 'off'} · '
        'radios ${s.driverCount} · links ${s.linkCount}';
  }

  // -- writes (validated, then applied through the surface) --

  /// Set one allowlisted setting. Key, value type, and range are
  /// validated against [chatSettingSpecs] first — an out-of-range
  /// value throws [ArgumentError] and applies nothing.
  @override
  Future<void> setSetting(String key, Object? value) async {
    _checkActive();
    _checkScope('set_setting', setting: key);
    _validateSettingValue(key, value);
    await _surface.applySetting(key, value!);
  }

  @override
  Future<void> setDipThreshold(double v) async {
    _checkActive();
    _checkScope('set_threshold');
    _range(v, 3, 12, 'dip threshold');
    await _surface.setDipThreshold(v);
  }

  @override
  Future<void> setWifiDipThresholdDb(double v) async {
    _checkActive();
    _checkScope('set_threshold');
    _range(v, 3, 12, 'Wi-Fi threshold');
    await _surface.setWifiDipThresholdDb(v);
  }

  @override
  Future<void> setConfirmPolls(int v) async {
    _checkActive();
    _checkScope('set_detector');
    _intRange(v, 1, 5, 'confirm polls');
    await _surface.setConfirmPolls(v);
  }

  @override
  Future<void> setBaselineWindow(int v) async {
    _checkActive();
    _checkScope('set_detector');
    _intRange(v, 30, 600, 'baseline window');
    await _surface.setBaselineWindow(v);
  }

  @override
  Future<void> setPollInterval(double v) async {
    _checkActive();
    _checkScope('set_detector');
    _range(v, 0.1, 60, 'poll interval');
    await _surface.setPollInterval(v);
  }

  @override
  Future<void> setAlertsEnabled(bool v) async {
    _checkActive();
    _checkScope('set_setting', setting: 'alerts_enabled');
    await _surface.setAlertsEnabled(v);
  }

  @override
  Future<void> setRadioEnabled(int index, bool enabled) async {
    _checkActive();
    _checkScope('set_radio_enabled');
    if (index < 0 || index >= _surface.radios.length) {
      throw ArgumentError(
        'no radio $index (${_surface.radios.length} configured)',
      );
    }
    await _surface.setRadioEnabled(index, enabled);
  }

  @override
  void startMonitoring() {
    _checkActive();
    _checkScope('start_monitoring');
    _surface.start();
  }

  @override
  void stopMonitoring() {
    _checkActive();
    _checkScope('stop_monitoring');
    _surface.stop();
  }

  @override
  void speakTest() {
    _checkActive();
    _checkScope('speak_test');
    _surface.speakTest();
  }

  // -- snapshot / restore --

  /// Plain-data copy of the pre-run state, for the worker
  /// isolate: everything the recording bridge reads or writes,
  /// plus the static status facts its `status()` needs. Plain
  /// maps/lists/numbers/bools only, so it crosses the isolate
  /// boundary. Executor-facing, not snippet-facing.
  Map<String, Object?> workerSnapshot() {
    final snap = snapshot();
    final status = _surface.statusSnapshot();
    return {
      'settings': snap.settings,
      'dipThreshold': snap.dipThreshold,
      'wifiDipThresholdDb': snap.wifiDipThresholdDb,
      'confirmPolls': snap.confirmPolls,
      'baselineWindow': snap.baselineWindow,
      'pollInterval': snap.pollInterval,
      'polling': snap.polling,
      'radioEnabled': snap.radioEnabled,
      'simulatedMode': status.simulatedMode,
      'driverCount': status.driverCount,
      'linkCount': status.linkCount,
      if (scope != null) 'scopeActions': scope!.actions.toList(),
      if (scope != null) 'scopeSettings': scope!.settings.toList(),
    };
  }

  Object? _tryRead(String key) {
    try {
      return _surface.readSetting(key);
    } catch (_) {
      return null;
    }
  }

  ChatCodeSnapshot snapshot() => ChatCodeSnapshot(
        settings: {
          for (final key in chatSettingSpecs.keys)
            key: _tryRead(key),
        },
        dipThreshold: _surface.dipThreshold,
        wifiDipThresholdDb: _surface.wifiDipThresholdDb,
        confirmPolls: _surface.confirmPolls,
        baselineWindow: _surface.baselineWindow,
        pollInterval: _surface.pollInterval,
        polling: _surface.polling,
        radioEnabled: [for (final r in _surface.radios) r.enabled],
      );

  /// Restore a snapshot, best-effort per field: every field is
  /// attempted even when an earlier one fails, and the first
  /// failure is rethrown afterwards so the caller can report
  /// honestly instead of claiming a clean rollback.
  Future<void> restore(ChatCodeSnapshot snap) async {
    Object? firstError;
    Future<void> attempt(Future<void> Function() fn) async {
      try {
        await fn();
      } catch (e) {
        firstError ??= e;
      }
    }

    for (final e in snap.settings.entries) {
      if (e.value == null) continue;
      await attempt(() => _surface.applySetting(e.key, e.value!));
    }
    await attempt(() => _surface.setDipThreshold(snap.dipThreshold));
    await attempt(
        () => _surface.setWifiDipThresholdDb(snap.wifiDipThresholdDb));
    await attempt(() => _surface.setConfirmPolls(snap.confirmPolls));
    await attempt(() => _surface.setBaselineWindow(snap.baselineWindow));
    await attempt(() => _surface.setPollInterval(snap.pollInterval));
    for (var i = 0; i < snap.radioEnabled.length; i++) {
      if (i >= _surface.radios.length) break;
      final want = snap.radioEnabled[i];
      await attempt(() => _surface.setRadioEnabled(i, want));
    }
    if (snap.polling != _surface.polling) {
      if (snap.polling) {
        _surface.start();
      } else {
        _surface.stop();
      }
    }
    if (firstError != null) throw firstError!;
  }

  // -- validation (mirrors the Jev ranges) --
  //
  // Static so the worker-side recording bridge validates with
  // exactly the same rules (same file, same methods — no copy
  // to drift). The live bridge re-validates on apply.

  static void _validateSettingKey(String key) {
    if (!chatSettingSpecs.containsKey(key)) {
      throw ArgumentError('unknown setting: $key');
    }
  }

  static void _validateSettingValue(String key, Object? value) {
    final spec = chatSettingSpecs[key];
    if (spec == null) throw ArgumentError('unknown setting: $key');
    final ok = switch (spec.type) {
      'bool' => value is bool,
      'int' => value is int &&
          (spec.min == null || value >= spec.min!) &&
          (spec.max == null || value <= spec.max!),
      'double' => value is num &&
          (spec.min == null || value >= spec.min!) &&
          (spec.max == null || value <= spec.max!),
      'string' => value is String && value.trim().isNotEmpty,
      _ => false,
    };
    if (!ok) {
      throw ArgumentError(
        'bad value for $key: $value '
        '(want ${spec.type}'
        '${spec.min != null ? ' ${spec.min}..${spec.max}' : ''})',
      );
    }
  }

  static void _range(double v, double min, double max, String what) {
    if (v < min || v > max) {
      throw ArgumentError('$what out of range: $v (want $min..$max)');
    }
  }

  static void _intRange(int v, int min, int max, String what) {
    if (v < min || v > max) {
      throw ArgumentError('$what out of range: $v (want $min..$max)');
    }
  }

  static String _fmtDb(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
}

// ------------------------------------------------------------------
// Worker-isolate bridge: the same snippet-facing surface as
// [ChatCodeBridge], backed by a mutable copy of the pre-run
// snapshot instead of live state.
// ------------------------------------------------------------------

/// The bridge a snippet runs against inside the worker isolate.
/// Reads see the copy (so a snippet that sets then reads sees
/// its own write); writes validate with the live bridge's rules
/// ([ChatCodeBridge._validateSettingValue] etc. — the same
/// static methods, not a copy), update the copy, and append one
/// plain-data op to [changes]. (Confirm polls, baseline window,
/// and poll interval have no snippet read API, so those writes
/// are validated and recorded only — there is no copy field to
/// keep.) Nothing here touches the UI isolate: the ops cross
/// isolate applies them through the real bridge, which
/// re-validates every value. A `Timer` / `Future.delayed`
/// callback the snippet schedules dies with the worker isolate
/// — the host kills it as soon as the run returns — so no late
/// write can ever land.
class _RecordingChatCodeBridge implements ChatCodeBridgeApi {
  _RecordingChatCodeBridge(Map<String, Object?> snapshot)
      : _settings = Map<String, Object?>.from(snapshot['settings'] as Map),
        _dipThreshold = (snapshot['dipThreshold'] as num).toDouble(),
        _wifiDipThresholdDb =
            (snapshot['wifiDipThresholdDb'] as num).toDouble(),
        _polling = snapshot['polling'] as bool,
        _radioEnabled = [
          for (final v in snapshot['radioEnabled'] as List) v as bool,
        ],
        _simulatedMode = snapshot['simulatedMode'] as bool,
        _driverCount = snapshot['driverCount'] as int,
        _linkCount = snapshot['linkCount'] as int,
        _scope = snapshot['scopeActions'] == null
            ? null
            : ChatCodeScope(
                actions: (snapshot['scopeActions'] as List)
                    .map((e) => '$e')
                    .toSet(),
                settings: (snapshot['scopeSettings'] as List)
                    .map((e) => '$e')
                    .toSet(),
              );

  final Map<String, Object?> _settings;
  double _dipThreshold;
  double _wifiDipThresholdDb;
  bool _polling;
  final List<bool> _radioEnabled;
  final bool _simulatedMode;
  final int _driverCount;
  final int _linkCount;
  final ChatCodeScope? _scope;

  void _checkScope(String action, {String? setting}) =>
      _scope?.check(action, setting: setting);

  /// Intended changes, in call order. Plain data only — this is
  /// what crosses back to the UI isolate.
  final List<Map<String, Object?>> changes = [];

  void _record(Map<String, Object?> op) => changes.add(op);

  @override
  double dipThreshold() => _dipThreshold;

  @override
  double wifiDipThresholdDb() => _wifiDipThresholdDb;

  @override
  bool polling() => _polling;

  @override
  bool alertsEnabled() =>
      (_settings['alerts_enabled'] as bool?) ?? true;

  @override
  Object? setting(String key) {
    ChatCodeBridge._validateSettingKey(key);
    return _settings[key];
  }

  @override
  String status() {
    final s = _polling ? 'STARTED' : 'STOPPED';
    final mode = _simulatedMode ? 'SIMULATED' : 'LIVE';
    return 'Monitoring: $s ($mode) · '
        'RF threshold ${ChatCodeBridge._fmtDb(_dipThreshold)} dB · '
        'Wi-Fi threshold ${ChatCodeBridge._fmtDb(_wifiDipThresholdDb)} dB · '
        'alerts ${alertsEnabled() ? 'on' : 'off'} · '
        'radios $_driverCount · links $_linkCount';
  }

  @override
  Future<void> setSetting(String key, Object? value) async {
    _checkScope('set_setting', setting: key);
    ChatCodeBridge._validateSettingValue(key, value);
    _settings[key] = value;
    _record({'op': 'setSetting', 'key': key, 'value': value});
  }

  @override
  Future<void> setDipThreshold(double v) async {
    _checkScope('set_threshold');
    ChatCodeBridge._range(v, 3, 12, 'dip threshold');
    _dipThreshold = v;
    _record({'op': 'setDipThreshold', 'value': v});
  }

  @override
  Future<void> setWifiDipThresholdDb(double v) async {
    _checkScope('set_threshold');
    ChatCodeBridge._range(v, 3, 12, 'Wi-Fi threshold');
    _wifiDipThresholdDb = v;
    _record({'op': 'setWifiDipThresholdDb', 'value': v});
  }

  @override
  Future<void> setConfirmPolls(int v) async {
    _checkScope('set_detector');
    ChatCodeBridge._intRange(v, 1, 5, 'confirm polls');
    _record({'op': 'setConfirmPolls', 'value': v});
  }

  @override
  Future<void> setBaselineWindow(int v) async {
    _checkScope('set_detector');
    ChatCodeBridge._intRange(v, 30, 600, 'baseline window');
    _record({'op': 'setBaselineWindow', 'value': v});
  }

  @override
  Future<void> setPollInterval(double v) async {
    _checkScope('set_detector');
    ChatCodeBridge._range(v, 0.1, 60, 'poll interval');
    _record({'op': 'setPollInterval', 'value': v});
  }

  @override
  Future<void> setAlertsEnabled(bool v) async {
    _checkScope('set_setting', setting: 'alerts_enabled');
    _settings['alerts_enabled'] = v;
    _record({'op': 'setAlertsEnabled', 'value': v});
  }

  @override
  Future<void> setRadioEnabled(int index, bool enabled) async {
    _checkScope('set_radio_enabled');
    if (index < 0 || index >= _radioEnabled.length) {
      throw ArgumentError(
        'no radio $index (${_radioEnabled.length} configured)',
      );
    }
    _radioEnabled[index] = enabled;
    _record(
        {'op': 'setRadioEnabled', 'index': index, 'enabled': enabled});
  }

  @override
  void startMonitoring() {
    _checkScope('start_monitoring');
    _polling = true;
    _record({'op': 'startMonitoring'});
  }

  @override
  void stopMonitoring() {
    _checkScope('stop_monitoring');
    _polling = false;
    _record({'op': 'stopMonitoring'});
  }

  @override
  void speakTest() {
    _checkScope('speak_test');
    // No state: recorded so the UI isolate speaks only when the
    // run succeeds — a snippet that speaks then throws speaks
    // nothing.
    _record({'op': 'speakTest'});
  }
}

// ------------------------------------------------------------------
// Executor
// ------------------------------------------------------------------

/// Outcome of one snippet run.
class ChatCodeExecResult {
  const ChatCodeExecResult({
    required this.success,
    required this.reply,
    required this.before,
    required this.changed,
    this.error,
    this.value,
    this.timedOut = false,
  });

  /// True when the snippet compiled and ran without throwing.
  final bool success;

  /// One-line plain reply for the transcript.
  final String reply;

  /// Pre-run snapshot, for undo and for the failure rollback.
  /// Null when the run never reached the snapshot (over-long
  /// code rejected up front).
  final ChatCodeSnapshot? before;

  /// True when the run left bridged state different from [before].
  final bool changed;

  /// Plain failure reason, null on success.
  final String? error;

  /// The snippet's return value, as a short string, when it
  /// returned something non-null.
  final String? value;

  /// True when the worker isolate was killed by the timeout.
  /// A timed-out run changes nothing.
  final bool timedOut;
}

/// Runs one snippet against a bridge. Implementations never throw
/// for snippet faults: every failure comes back as a failed
/// [ChatCodeExecResult] with a plain reason.
abstract class ChatCodeExecutor {
  /// False when this build has no interpreter at all (the stub).
  bool get available;

  /// Plain reason when [available] is false, '' otherwise.
  String get unavailableReason;

  Future<ChatCodeExecResult> run(String code, ChatCodeBridge bridge);
}

/// Stub used only when dart_eval is not bundled in the build:
/// answers honestly and runs nothing. (Not the live path — the
/// pubspec pins dart_eval and the offline cache resolved it.)
class UnavailableChatCodeExecutor implements ChatCodeExecutor {
  @override
  bool get available => false;

  @override
  String get unavailableReason =>
      "code execution isn't available in this build — the Dart "
      'interpreter (dart_eval) is not bundled';

  @override
  Future<ChatCodeExecResult> run(
    String code,
    ChatCodeBridge bridge,
  ) async =>
      ChatCodeExecResult(
        success: false,
        reply: '$unavailableReason. Nothing ran.',
        before: null,
        changed: false,
        error: unavailableReason,
      );
}

// ------------------------------------------------------------------
// The import scan (B1). NOT a regex: a line-anchored regex was
// proven bypassable (Dec 9, 2026 — sibling re-review + this
// tree's own probe: a second directive on the same line, a
// comment between keyword and URI, or a leading block comment
// all slipped past `^import` and ran dart:io live, reading
// Platform.environment). This scan walks the source once,
// skipping comments (// and /* */) and string literals (single,
// double, triple-quoted, raw, with ${...} interpolation), and
// reads the URI literal after EVERY import/export keyword,
// wherever it sits — same line, deferred, multi-line, after
// code, with show/hide combinators. A mention inside a string
// or a comment is skipped, never a false hit. Comments are
// skipped inside ${...} interpolation too (a quote in a comment
// there used to desync the scan). The scan FAILS CLOSED: if it
// cannot finish (unterminated string/comment, unbalanced
// interpolation) the run is rejected with a distinct scan error
// instead of passing on the hope that dart_eval fails to compile
// the malformed construct. The URI is compared as written:
// an escape-spelled URI ('dart:\x69o') never equals an allowed
// one, so it is rejected — the safe direction.
// The allowlist itself lives in
// [DartEvalChatCodeExecutor._deniedImport]: only the bridge
// import and the permission-safe dart: surface pass.
// ------------------------------------------------------------------

bool _isIdentStart(String c) {
  final code = c.codeUnitAt(0);
  return (code >= 65 && code <= 90) || // A-Z
      (code >= 97 && code <= 122) || // a-z
      code == 95 || // _
      code == 36; // $
}

bool _isIdentChar(String c) =>
    _isIdentStart(c) || (c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57);

bool _isTripleQuoted(String code, int i) =>
    i + 2 < code.length &&
    code[i + 1] == code[i] &&
    code[i + 2] == code[i];

/// Index just past the string literal starting at [i] (the
/// opening quote, or the `r` of a raw string), or -1 when the
/// literal is unterminated. Escapes are honoured in non-raw
/// strings so `\'` does not end the literal; `${...}`
/// interpolation is skipped with balanced braces, so a quote
/// nested inside an interpolation cannot end the outer literal
/// early. Raw strings have no escapes and no interpolation.
int _stringEnd(String code, int i) {
  final n = code.length;
  var j = i;
  var isRaw = false;
  if (code[j] == 'r') {
    isRaw = true;
    j++;
    if (j >= n) return -1;
  }
  if (j >= n || (code[j] != "'" && code[j] != '"')) return -1;
  final quote = code[j];
  final triple = _isTripleQuoted(code, j);
  j += triple ? 3 : 1;
  while (j < n) {
    final c = code[j];
    if (!isRaw && c == '\\') {
      j += 2;
      continue;
    }
    if (!isRaw && c == r'$' && j + 1 < n && code[j + 1] == '{') {
      j = _interpolationEnd(code, j + 2);
      if (j == -1) return -1;
      continue;
    }
    if (c == quote) {
      if (triple) {
        if (j + 2 < n && code[j + 1] == quote && code[j + 2] == quote) {
          return j + 3;
        }
        j++;
        continue;
      }
      return j + 1;
    }
    j++;
  }
  return -1;
}

/// Index just past the `}` closing the `${...` interpolation
/// starting at [i] (the first char after `${`), or -1 when
/// unbalanced. Nested strings are skipped whole, so braces and
/// quotes inside them cannot confuse the depth count. Comments
/// are skipped whole too: a quote inside a `/* */` or `//`
/// comment within an interpolation must not start a string, or
/// the scan desyncs and can miss a later directive. An
/// unterminated block comment inside an interpolation is
/// unbalanced too, so it also returns -1.
int _interpolationEnd(String code, int i) {
  final n = code.length;
  var depth = 1;
  var j = i;
  while (j < n && depth > 0) {
    final c = code[j];
    if (c == '/' && j + 1 < n && code[j + 1] == '/') {
      final nl = code.indexOf('\n', j + 2);
      j = nl == -1 ? n : nl + 1;
      continue;
    }
    if (c == '/' && j + 1 < n && code[j + 1] == '*') {
      final end = code.indexOf('*/', j + 2);
      if (end == -1) return -1;
      j = end + 2;
      continue;
    }
    if (c == "'" || c == '"') {
      j = _stringEnd(code, j);
      if (j == -1) return -1;
      continue;
    }
    if (c == 'r' && j + 1 < n && (code[j + 1] == "'" || code[j + 1] == '"')) {
      j = _stringEnd(code, j);
      if (j == -1) return -1;
      continue;
    }
    if (c == '{') depth++;
    if (c == '}') depth--;
    j++;
  }
  return depth == 0 ? j : -1;
}

/// Skip whitespace and comments starting at [i]; return the first
/// index that is neither (or the end of the source), or -1 when a
/// block comment is unterminated. A line comment running to the
/// end of the source is NOT unterminated — it is a complete
/// comment — so it returns [n], not -1.
int _skipWsAndComments(String code, int i) {
  final n = code.length;
  while (i < n) {
    final c = code[i];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
      i++;
      continue;
    }
    if (c == '/' && i + 1 < n && code[i + 1] == '/') {
      final nl = code.indexOf('\n', i + 2);
      if (nl == -1) return n;
      i = nl + 1;
      continue;
    }
    if (c == '/' && i + 1 < n && code[i + 1] == '*') {
      final end = code.indexOf('*/', i + 2);
      if (end == -1) return -1;
      i = end + 2;
      continue;
    }
    return i;
  }
  return i;
}

/// True when a string literal starts at [i] (the opening quote,
/// or the `r` of a raw string).
bool _startsStringAt(String code, int i) {
  final n = code.length;
  if (i >= n) return false;
  if (code[i] == "'" || code[i] == '"') return true;
  return code[i] == 'r' &&
      i + 1 < n &&
      (code[i + 1] == "'" || code[i + 1] == '"');
}

/// The raw contents of the string literal starting at [i] (the
/// opening quote, or the `r` of a raw string), or null when [i]
/// does not start a string or the literal is unterminated. Raw
/// on purpose: the value is compared as written, so no
/// unescaping — an escape-spelled URI can never equal an allowed
/// one.
String? _stringValue(String code, int i) {
  final n = code.length;
  if (i >= n) return null;
  var j = i;
  if (code[j] == 'r') {
    j++;
    if (j >= n) return null;
  }
  if (j >= n || (code[j] != "'" && code[j] != '"')) return null;
  final triple = _isTripleQuoted(code, j);
  final contentStart = j + (triple ? 3 : 1);
  final end = _stringEnd(code, i);
  if (end == -1) return null;
  final contentEnd = end - (triple ? 3 : 1);
  if (contentEnd < contentStart) return null;
  return code.substring(contentStart, contentEnd);
}

/// The import scan result: the first denied import/export URI in
/// [code] ([disallowed]), or null when every import/export is
/// allowed (or there are none).
///
/// FAIL-CLOSED: [scanError] is non-null when the scan itself
/// could not be completed — an unterminated string, an
/// unterminated block comment, or an unbalanced interpolation.
/// A scan that cannot prove there is no denied import must
/// reject the run, not pass it. The caller surfaces [scanError]
/// as a distinct rejection, never as a fake 'not allowed' URI.
///
/// A bare `import`/`export` used as an identifier is not a
/// directive: it is only a directive when a string literal
/// follows the keyword (after whitespace and comments), and only
/// then is the URI checked. A string literal that STARTS after
/// the keyword but never ends is a scan error, not a
/// non-directive — the URI could be hiding a denied import the
/// scan never saw.
({String? disallowed, String? scanError}) _scanImports(String code) {
  const scanError = 'unterminated string or comment';
  final n = code.length;
  var i = 0;
  while (i < n) {
    final c = code[i];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
      i++;
      continue;
    }
    if (c == '/' && i + 1 < n && code[i + 1] == '/') {
      final nl = code.indexOf('\n', i + 2);
      i = nl == -1 ? n : nl + 1;
      continue;
    }
    if (c == '/' && i + 1 < n && code[i + 1] == '*') {
      final end = code.indexOf('*/', i + 2);
      if (end == -1) {
        return (disallowed: null, scanError: scanError);
      }
      i = end + 2;
      continue;
    }
    if (c == "'" || c == '"') {
      final end = _stringEnd(code, i);
      if (end == -1) {
        return (disallowed: null, scanError: scanError);
      }
      i = end;
      continue;
    }
    if (_isIdentStart(c)) {
      // A raw string literal: `r` immediately followed by a quote.
      if (c == 'r' && i + 1 < n && (code[i + 1] == "'" || code[i + 1] == '"')) {
        final end = _stringEnd(code, i);
        if (end == -1) {
          return (disallowed: null, scanError: scanError);
        }
        i = end;
        continue;
      }
      final start = i;
      while (i < n && _isIdentChar(code[i])) {
        i++;
      }
      final word = code.substring(start, i);
      if (word == 'import' || word == 'export') {
        i = _skipWsAndComments(code, i);
        if (i == -1) {
          return (disallowed: null, scanError: scanError);
        }
        if (!_startsStringAt(code, i)) continue;
        final uri = _stringValue(code, i);
        if (uri == null) {
          // A string started here but never ended.
          return (disallowed: null, scanError: scanError);
        }
        if (DartEvalChatCodeExecutor._deniedImport(uri)) {
          return (disallowed: uri, scanError: null);
        }
        // _stringValue succeeded, so the literal is terminated.
        i = _stringEnd(code, i);
      }
      continue;
    }
    i++;
  }
  return (disallowed: null, scanError: null);
}

/// The real executor: dart_eval, compile-first, snapshot before
/// running, restore on ANY failure, every run logged — with the
/// snippet itself running in a worker isolate
/// ([_codeExecWorker]) against a recording bridge, so a tight
/// loop is killed by the timeout instead of blocking the UI
/// thread. The UI isolate applies the recorded changes only
/// after the worker returns, through the real bridge.
class DartEvalChatCodeExecutor implements ChatCodeExecutor {
  DartEvalChatCodeExecutor({
    this.logSink,
    this.timeout = const Duration(seconds: 10),
    this.spawnWorker,
  });

  /// Where log entries go. Null = no logging (tests that do not
  /// care about the log); production passes the file log.
  final ChatCodeExecLogSink? logSink;

  /// Wall time after which the worker isolate is killed. Covers
  /// compile + run — NOT the apply phase (see
  /// [maxCodeExecChanges]). Spawn failure fails the run closed;
  /// there is no inline fallback.
  final Duration timeout;

  /// Overrides how the worker isolate is started (see
  /// [ChatCodeWorkerSpawner]). Null means [Isolate.spawn].
  final ChatCodeWorkerSpawner? spawnWorker;

  @override
  bool get available => true;

  @override
  String get unavailableReason => '';

  /// Log a `run_dart` that never reached the engine — the
  /// operator switch refusing it. Used by the controller gate;
  /// the refusal is a rejected run in the audit log, not silence.
  Future<void> logRejectedRun(String code, String error) async {
    await _log(ChatCodeExecLogEntry(
      timestamp: DateTime.now(),
      code: code,
      outcome: 'rejected',
      error: error,
      changed: false,
    ));
  }

  @override
  Future<ChatCodeExecResult> run(
    String code,
    ChatCodeBridge bridge,
  ) async {
    if (code.isEmpty || code.length > 8000) {
      final reason = code.isEmpty
          ? 'empty code — nothing to run'
          : 'code is ${code.length} chars (max 8000) — too long to run';
      final entry = ChatCodeExecLogEntry(
        timestamp: DateTime.now(),
        code: code,
        outcome: 'rejected',
        error: reason,
        changed: false,
      );
      await _log(entry);
      return ChatCodeExecResult(
        success: false,
        reply: '$reason. Nothing changed.',
        before: null,
        changed: false,
        error: reason,
      );
    }

    final before = bridge.snapshot();
    final workerSnapshot = bridge.workerSnapshot();
    String? error;
    String? value;
    var outcome = 'success';
    var timedOut = false;
    try {
      // The snippet runs in the worker isolate against the
      // recording bridge. NOTHING is applied yet: a throw, a
      // timeout, or one invalid recorded change applies nothing.
      final run = await _runGuarded(code, workerSnapshot);
      if (!run.ok) {
        error = _cleanError(run.error ?? 'Unknown interpreter error.');
        outcome = 'failure';
        timedOut = run.timedOut;
      } else if (run.changes.length > maxCodeExecChanges) {
        // Change cap: reject the whole batch, nothing applied.
        error = 'Too many changes (${run.changes.length}) — at most '
            '$maxCodeExecChanges per run';
        outcome = 'rejected';
      } else {
        try {
          for (final op in run.changes) {
            await _applyRecordedOp(bridge, op);
          }
          if (run.value != null) value = _shortValue(run.value);
        } catch (e) {
          // An apply failed mid-batch: roll the whole run back
          // best-effort and report honestly instead of claiming
          // a clean failure.
          error = _cleanError(e);
          outcome = 'failure';
          try {
            await bridge.restore(before);
          } catch (restoreError) {
            error = '$error (rollback also failed: '
                '${_cleanError(restoreError)} — check the settings '
                'before continuing)';
          }
        }
      }
    } catch (e) {
      // _runGuarded never throws (spawn failure is a failed run),
      // but a surprise on the apply path must still fail plainly.
      error ??= _cleanError(e);
      outcome = 'failure';
      try {
        await bridge.restore(before);
      } catch (_) {}
    } finally {
      // The run is over: the real bridge was never handed to the
      // snippet (the worker had the recording bridge), but
      // invalidate it anyway so a bridge a caller reuses after
      // this run cannot mutate state past the rollback.
      bridge.invalidate();
    }

    final changed = !before.sameAs(bridge.snapshot());

    final entry = ChatCodeExecLogEntry(
      timestamp: DateTime.now(),
      code: code,
      outcome: outcome,
      error: error,
      changed: changed,
    );
    await _log(entry);

    if (error != null) {
      return ChatCodeExecResult(
        success: false,
        reply: 'Code didn’t run — $error Nothing changed.',
        before: before,
        changed: false,
        error: error,
        timedOut: timedOut,
      );
    }
    return ChatCodeExecResult(
      success: true,
      reply: 'Code ran${changed ? '' : ' (nothing changed)'}'
          '${value == null ? '' : ' — returned $value'}.',
      before: before,
      changed: changed,
      value: value,
    );
  }

  Future<void> _log(ChatCodeExecLogEntry entry) async {
    final sink = logSink;
    if (sink == null) return;
    try {
      await sink(entry.toJson());
    } catch (_) {
      // Logging must never fail the run it records.
    }
  }

  /// Worker isolate first, and ONLY the worker isolate. A
  /// timeout is a RESULT, never a throw — it must not trigger a
  /// retry. Only spawn failure throws, and it is retried once
  /// (a transient spawn failure should not fail a good run); a
  /// second failure fails the run CLOSED — nothing ran, nothing
  /// changed. There is no inline fallback: an unguarded run on
  /// the UI isolate could hang the app with no timeout kill.
  Future<_SnippetRun> _runGuarded(
    String code,
    Map<String, Object?> snapshot,
  ) async {
    try {
      return await _runInIsolate(code, snapshot, timeout,
          spawnWorker: spawnWorker);
    } catch (_) {
      // Spawn failed — one retry, then fail closed.
    }
    try {
      return await _runInIsolate(code, snapshot, timeout,
          spawnWorker: spawnWorker);
    } catch (e) {
      return _SnippetRun.error(
        'Code execution unavailable — the worker isolate could not '
        'start ($e). Nothing ran, nothing changed.',
      );
    }
  }

  /// Apply one recorded worker op through the real bridge, which
  /// re-validates key, type, and range before applying anything.
  /// An unknown op is a failure, never a skip — the worker must
  /// never be able to smuggle an unrecognised change past apply.
  static Future<void> _applyRecordedOp(
    ChatCodeBridge bridge,
    Map<String, Object?> op,
  ) async {
    switch (op['op']) {
      case 'setSetting':
        await bridge.setSetting(op['key'] as String, op['value']);
        return;
      case 'setDipThreshold':
        await bridge.setDipThreshold((op['value'] as num).toDouble());
        return;
      case 'setWifiDipThresholdDb':
        await bridge.setWifiDipThresholdDb((op['value'] as num).toDouble());
        return;
      case 'setConfirmPolls':
        await bridge.setConfirmPolls(_asInt(op['value'], 'confirm polls'));
        return;
      case 'setBaselineWindow':
        await bridge.setBaselineWindow(_asInt(op['value'], 'baseline window'));
        return;
      case 'setPollInterval':
        await bridge.setPollInterval((op['value'] as num).toDouble());
        return;
      case 'setAlertsEnabled':
        await bridge.setAlertsEnabled(op['value'] as bool);
        return;
      case 'setRadioEnabled':
        await bridge.setRadioEnabled(
          _asInt(op['index'], 'radio index'),
          op['enabled'] as bool,
        );
        return;
      case 'startMonitoring':
        bridge.startMonitoring();
        return;
      case 'stopMonitoring':
        bridge.stopMonitoring();
        return;
      case 'speakTest':
        bridge.speakTest();
        return;
      default:
        throw StateError('unknown recorded code change: ${op['op']}');
    }
  }

  /// An int op value must BE an int: a 3.9 double is rejected,
  /// not silently truncated to 3 by `.toInt()`.
  static int _asInt(Object? v, String what) {
    final n = v as num;
    if (n is int) return n;
    if (n == n.roundToDouble()) return n.toInt();
    throw ArgumentError('$what must be a whole number, got $v');
  }

  /// One top-level `import 'uri';` line (single-line form — the
  /// form a model writes). `show`/`hide`/`as` combinators ride
  /// along in the matched line.
  static final _importLinePattern =
      RegExp(r"""^import\s+['"]([^'"]+)['"]\s*(as\s+\w+\s*)?(show\s+[^;]+|hide\s+[^;]+)?;""");

  /// Imports a snippet may never carry (B2). Enforced by the
  /// real import scan ([_scanImports]) on the raw source before
  /// anything compiles — not by the line pattern in [_wrap],
  /// which a second directive on the same line, a comment, or a
  /// leading block comment could slip past. dart_eval registers
  /// its dart:io bridge by default, and `Platform.environment` /
  /// `Platform.executable` carry NO permission check — without
  /// this rejection a snippet could read host environment
  /// variables (tokens/paths on the operator's PC). File, network,
  /// and process access are permission-denied by dart_eval with
  /// no grants (verified by test), but the import itself is
  /// rejected up front so the claim "no arbitrary imports" holds
  /// for every import, not just the denied ones. dart:isolate /
  /// dart:developer are defence in depth (spawn / side channels);
  /// dart:ffi is not bridged at all. Any other `package:` import
  /// is rejected too — only the bridge itself is reachable.
  /// The remaining `dart:` surface (core/async/math/convert/
  /// collection/typed_data) is permission-safe stdlib.
  static bool _deniedImport(String uri) {
    if (uri == chatBridgeLibraryUri) return false;
    if (uri.startsWith('package:')) return true;
    return switch (uri) {
      'dart:io' || 'dart:isolate' || 'dart:developer' || 'dart:ffi' => true,
      _ => false,
    };
  }

  /// Shape the snippet into a `main()` the compiler accepts.
  /// The import scan ([_scanImports]) runs FIRST on the raw
  /// source: any denied import/export — dart:io, dart:isolate,
  /// dart:developer, dart:ffi, or any non-bridge package: import,
  /// wherever it sits — throws before compiling, so the run fails
  /// plainly with nothing applied. Top-level imports are then
  /// hoisted out of the snippet and placed at the top of the
  /// generated file (B3): a snippet that does not define its own
  /// `main` is wrapped in one, and an import inside a function
  /// body does not compile — which previously broke the documented
  /// bridge usage pattern verbatim.
  /// The bridge import is prepended unless the snippet already
  /// carries it. A snippet that defines its own `main` is used
  /// as-is; otherwise statements are wrapped — async when the
  /// snippet awaits, sync otherwise — and a bare expression is
  /// wrapped as a return.
  static String _wrap(String code) {
    final src = code.trim();
    final scan = _scanImports(src);
    if (scan.disallowed != null) {
      throw ArgumentError('import not allowed in run_dart: ${scan.disallowed}');
    }
    if (scan.scanError != null) {
      throw ArgumentError('run_dart import scan failed: ${scan.scanError}');
    }
    final imports = <String>[];
    final body = StringBuffer();
    for (final line in src.split('\n')) {
      final trimmed = line.trim();
      final m = _importLinePattern.firstMatch(trimmed);
      if (m != null) {
        final uri = m.group(1)!;
        if (_deniedImport(uri)) {
          throw ArgumentError('import not allowed in run_dart: $uri');
        }
        imports.add(trimmed);
      } else {
        body.writeln(line);
      }
    }
    final rest = body.toString().trim();
    if (rest.isEmpty) {
      throw ArgumentError('code is only imports — nothing to run');
    }
    final importBlock = [
      "import '$chatBridgeLibraryUri';",
      ...imports.where((i) => !i.contains(chatBridgeLibraryUri)),
    ].join('\n');
    if (RegExp(r'\bmain\s*\(').hasMatch(rest)) return '$importBlock\n$rest';
    if (rest.contains('await')) {
      return '$importBlock\nFuture<void> main() async {\n$rest\n}';
    }
    if (rest.contains(';') || rest.contains('{')) {
      return '$importBlock\ndynamic main() {\n$rest\n}';
    }
    return '$importBlock\ndynamic main() {\nreturn ($rest);\n}';
  }

  static String _cleanError(Object e) {
    final s = '$e';
    return s.replaceFirst(
      RegExp(r'^(Bad state: |StateError: |Invalid argument\(s\): )'),
      '',
    );
  }

  static String _shortValue(Object? v) {
    final s = '$v';
    return s.length <= 80 ? s : '${s.substring(0, 77)}…';
  }
}

// ------------------------------------------------------------------
// The snippet runner: one host only (the worker isolate). It
// ONLY interprets: it never touches app state, never applies a
// change, never writes a log. Everything it returns is plain data.
// ------------------------------------------------------------------

/// Worker entry: receives {'port', 'code', 'snapshot'}, sends one
/// {'ok', 'value'|'error', 'changes'} map back, then exits (the
/// host kills the isolate after the first answer either way).
Future<void> _codeExecWorker(Map<String, Object?> message) async {
  final port = message['port'] as SendPort;
  final code = message['code'] as String;
  final snapshot = message['snapshot'] as Map<String, Object?>;
  port.send(await _runSnippet(code, snapshot));
}

/// Compile + run one snippet against its snapshot copy, through
/// the recording bridge. All interpreter errors are caught here
/// and returned as data — an exception NEVER escapes this
/// function to the isolate host. A plain await under try/catch —
/// NOT a guarded zone (verified Dec 9, 2026: `runZonedGuarded`
/// swallows the body's async error into the zone handler and the
/// awaited future NEVER completes, hanging every failing run).
Future<Map<String, Object?>> _runSnippet(
  String code,
  Map<String, Object?> snapshot,
) async {
  try {
    final bridge = _RecordingChatCodeBridge(snapshot);
    final plugin = _ChatBridgePlugin(bridge);
    final compiler = Compiler();
    compiler.addPlugin(plugin);
    final program = compiler.compile({
      'outride': {'main.dart': DartEvalChatCodeExecutor._wrap(code)},
    });
    final runtime = Runtime.ofProgram(program);
    runtime.addPlugin(plugin);
    final raw = runtime.executeLib('package:outride/main.dart', 'main');
    final awaited = raw is Future ? await raw : raw;
    // executeLib hands back boxed values ($double, $String, …)
    // for a main that returns one — unbox before reporting.
    final value =
        awaited is $Value ? awaited.$reified : awaited;
    // Normalize to plain data so the value AND the recorded
    // changes can cross the isolate boundary. A return that
    // cannot be JSON-encoded (a native object, NaN, an infinite
    // double) is an error, not a result.
    final normalizedValue = jsonDecode(jsonEncode(value));
    final normalizedChanges =
        jsonDecode(jsonEncode(bridge.changes)) as List;
    return {
      'ok': true,
      'value': normalizedValue,
      'changes': [
        for (final op in normalizedChanges) op as Map<String, Object?>,
      ],
    };
  } catch (e) {
    return {
      'ok': false,
      'error': DartEvalChatCodeExecutor._cleanError(e),
      'changes': const <Map<String, Object?>>[],
    };
  }
}

class _SnippetRun {
  const _SnippetRun({
    required this.ok,
    this.value,
    this.changes = const [],
    this.error,
    this.timedOut = false,
  });

  final bool ok;
  final Object? value;

  /// Intended changes the snippet recorded, in call order.
  /// Empty unless [ok] is true.
  final List<Map<String, Object?>> changes;
  final String? error;
  final bool timedOut;

  factory _SnippetRun.fromWorkerMap(Map<String, Object?> m) {
    if (m['ok'] == true) {
      return _SnippetRun(
        ok: true,
        value: m['value'],
        changes: [
          for (final op in (m['changes'] as List? ?? const []))
            Map<String, Object?>.from(op as Map),
        ],
      );
    }
    return _SnippetRun(
      ok: false,
      error: '${m['error'] ?? 'Unknown interpreter error'}',
    );
  }

  factory _SnippetRun.error(
    String message, {
    bool timedOut = false,
  }) =>
      _SnippetRun(
        ok: false,
        error: message,
        timedOut: timedOut,
      );
}

/// How the worker isolate is started. Null means [Isolate.spawn];
/// a test may pass a throwing spawner to prove spawn failure fails
/// the run closed instead of running inline. The entry point is
/// always [_codeExecWorker] — only the spawn step is swappable.
typedef ChatCodeWorkerSpawner = Future<Isolate> Function(
  Map<String, Object?> message,
  SendPort errorPort,
);

/// The default worker spawn: a real [Isolate.spawn] of
/// [_codeExecWorker]. A named top-level function (rather than an
/// inline call) so a test spawner can delegate to the real spawn
/// after simulating one transient failure.
Future<Isolate> defaultChatCodeWorkerSpawn(
  Map<String, Object?> message,
  SendPort errorPort,
) =>
    Isolate.spawn<Map<String, Object?>>(
      _codeExecWorker,
      message,
      onError: errorPort,
    );

/// Run the snippet in a worker isolate with a timeout kill. Only
/// isolate SPAWN failure throws (the caller retries once, then
/// fails closed); every other outcome — result, interpreter error,
/// worker crash, timeout — is returned as a [_SnippetRun].
Future<_SnippetRun> _runInIsolate(
  String code,
  Map<String, Object?> snapshot,
  Duration timeout, {
  ChatCodeWorkerSpawner? spawnWorker,
}) async {
  final receivePort = ReceivePort();
  final errorPort = ReceivePort();
  Isolate? isolate;
  try {
    final message = <String, Object?>{
      'port': receivePort.sendPort,
      'code': code,
      'snapshot': snapshot,
    };
    isolate = await (spawnWorker ?? defaultChatCodeWorkerSpawn)
        .call(message, errorPort.sendPort);
    final run = await Future.any([
      receivePort.first.then(
        (m) => _SnippetRun.fromWorkerMap(m as Map<String, Object?>),
      ),
      errorPort.first.then(
        (e) => _SnippetRun.error(
          'Interpreter worker failed: ${_truncate('$e', 300)}',
        ),
      ),
      Future.delayed(
        timeout,
        () => _SnippetRun.error(
          'Timed out after ${_fmtTimeout(timeout)} — snippet killed, '
          'nothing changed.',
          timedOut: true,
        ),
      ),
    ]);
    if (run.timedOut) isolate.kill(priority: Isolate.immediate);
    return run;
  } finally {
    receivePort.close();
    errorPort.close();
    // Harmless when the worker already exited after answering.
    isolate?.kill(priority: Isolate.immediate);
  }
}

String _truncate(String s, int max) =>
    s.length <= max ? s : '${s.substring(0, max)}…';

String _fmtTimeout(Duration timeout) => timeout.inSeconds >= 1
    ? '${timeout.inSeconds}s'
    : '${timeout.inMilliseconds}ms';

// ------------------------------------------------------------------
// Bridge plugin: declares the bridge functions to the compiler
// and registers their host implementations with the runtime.
// ------------------------------------------------------------------

/// The bridge functions, as the snippet sees them. Types mirror
/// the [ChatCodeBridgeApi] methods; ranges are re-validated in the
/// bridge itself, so the declaration is the shape, not the guard.
/// The same plugin serves the live bridge (kept for the
/// apply-phase wiring) and the recording bridge (the worker).
class _ChatBridgePlugin implements EvalPlugin {
  _ChatBridgePlugin(this.bridge);

  final ChatCodeBridgeApi bridge;

  @override
  String get identifier => 'package:outride/chat_bridge';

  static const _lib = chatBridgeLibraryUri;

  static BridgeTypeAnnotation _t(BridgeTypeSpec spec) =>
      BridgeTypeAnnotation(BridgeTypeRef(spec));

  static BridgeTypeAnnotation _futureVoid() => const BridgeTypeAnnotation(
        BridgeTypeRef(CoreTypes.future, [
          BridgeTypeAnnotation(BridgeTypeRef(CoreTypes.voidType)),
        ]),
      );

  static final List<BridgeFunctionDeclaration> _declarations = [
    BridgeFunctionDeclaration(
      _lib,
      'setSetting',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [
          BridgeParameter('key', _t(CoreTypes.string), false),
          BridgeParameter('value', _t(CoreTypes.object), false),
        ],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setDipThreshold',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [BridgeParameter('value', _t(CoreTypes.double), false)],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setWifiDipThresholdDb',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [BridgeParameter('value', _t(CoreTypes.double), false)],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setConfirmPolls',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [BridgeParameter('value', _t(CoreTypes.int), false)],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setBaselineWindow',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [BridgeParameter('value', _t(CoreTypes.int), false)],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setPollInterval',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [BridgeParameter('value', _t(CoreTypes.double), false)],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setAlertsEnabled',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [BridgeParameter('value', _t(CoreTypes.bool), false)],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setRadioEnabled',
      BridgeFunctionDef(
        returns: _futureVoid(),
        params: [
          BridgeParameter('index', _t(CoreTypes.int), false),
          BridgeParameter('enabled', _t(CoreTypes.bool), false),
        ],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'startMonitoring',
      BridgeFunctionDef(returns: _t(CoreTypes.voidType)),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'stopMonitoring',
      BridgeFunctionDef(returns: _t(CoreTypes.voidType)),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'speakTest',
      BridgeFunctionDef(returns: _t(CoreTypes.voidType)),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'dipThreshold',
      BridgeFunctionDef(returns: _t(CoreTypes.double)),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'wifiDipThresholdDb',
      BridgeFunctionDef(returns: _t(CoreTypes.double)),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'polling',
      BridgeFunctionDef(returns: _t(CoreTypes.bool)),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'alertsEnabled',
      BridgeFunctionDef(returns: _t(CoreTypes.bool)),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'setting',
      BridgeFunctionDef(
        returns: const BridgeTypeAnnotation(
          BridgeTypeRef(CoreTypes.object),
          nullable: true,
        ),
        params: [BridgeParameter('key', _t(CoreTypes.string), false)],
      ),
    ),
    BridgeFunctionDeclaration(
      _lib,
      'status',
      BridgeFunctionDef(returns: _t(CoreTypes.string)),
    ),
  ];

  @override
  void configureForCompile(BridgeDeclarationRegistry registry) {
    for (final d in _declarations) {
      registry.defineBridgeTopLevelFunction(d);
    }
  }

  @override
  void configureForRuntime(Runtime runtime) {
    runtime
      ..registerBridgeFuncRegisters(_lib, 'setSetting', _setSetting)
      ..registerBridgeFuncRegisters(
          _lib, 'setDipThreshold', _setDipThreshold)
      ..registerBridgeFuncRegisters(
          _lib, 'setWifiDipThresholdDb', _setWifiDipThresholdDb)
      ..registerBridgeFuncRegisters(
          _lib, 'setConfirmPolls', _setConfirmPolls)
      ..registerBridgeFuncRegisters(
          _lib, 'setBaselineWindow', _setBaselineWindow)
      ..registerBridgeFuncRegisters(
          _lib, 'setPollInterval', _setPollInterval)
      ..registerBridgeFuncRegisters(
          _lib, 'setAlertsEnabled', _setAlertsEnabled)
      ..registerBridgeFuncRegisters(
          _lib, 'setRadioEnabled', _setRadioEnabled)
      ..registerBridgeFuncRegisters(
          _lib, 'startMonitoring', _startMonitoring)
      ..registerBridgeFuncRegisters(_lib, 'stopMonitoring', _stopMonitoring)
      ..registerBridgeFuncRegisters(_lib, 'speakTest', _speakTest)
      ..registerBridgeFuncRegisters(_lib, 'dipThreshold', _dipThreshold)
      ..registerBridgeFuncRegisters(
          _lib, 'wifiDipThresholdDb', _wifiDipThresholdDb)
      ..registerBridgeFuncRegisters(_lib, 'polling', _polling)
      ..registerBridgeFuncRegisters(_lib, 'alertsEnabled', _alertsEnabled)
      ..registerBridgeFuncRegisters(_lib, 'setting', _setting)
      ..registerBridgeFuncRegisters(_lib, 'status', _status);
  }

  // -- register-func ABI: R/S hold args 0/1, C holds the count
  // (under three args) or the remaining args. Args arrive boxed
  // as $Value; $value unboxes them to plain Dart values. --

  static Object? _arg(Object? r, Object? s, Object? c, int index) {
    if (index == 0) return (r as $Value?)?.$value;
    if (index == 1) return (s as $Value?)?.$value;
    return ((c as List<Object?>)[index - 2] as $Value?)?.$value;
  }

  /// An int argument must BE an int: a 3.9 double is rejected,
  /// not silently truncated to 3 by `.toInt()`.
  static int _asInt(Object? v, String what) {
    final n = v as num;
    if (n is int) return n;
    if (n == n.roundToDouble()) return n.toInt();
    throw ArgumentError('$what must be a whole number, got $v');
  }

  $Value? _async(Runtime runtime, Future<void> fut) =>
      // No runtimeTypeId: $Future falls back to the wrapped
      // value's runtime type, which is all an awaited
      // Future<void> bridge result needs.
      $Future.wrap(fut, runtime: runtime);

  $Value? _setSetting(Runtime runtime, Object? r, Object? s, Object? c) {
    final key = _arg(r, s, c, 0) as String;
    final value = _arg(r, s, c, 1);
    return _async(runtime, bridge.setSetting(key, value));
  }

  $Value? _setDipThreshold(Runtime runtime, Object? r, Object? s, Object? c) =>
      _async(runtime,
          bridge.setDipThreshold((_arg(r, s, c, 0) as num).toDouble()));

  $Value? _setWifiDipThresholdDb(
          Runtime runtime, Object? r, Object? s, Object? c) =>
      _async(runtime,
          bridge.setWifiDipThresholdDb((_arg(r, s, c, 0) as num).toDouble()));

  $Value? _setConfirmPolls(Runtime runtime, Object? r, Object? s, Object? c) =>
      _async(runtime,
          bridge.setConfirmPolls(_asInt(_arg(r, s, c, 0), 'confirm polls')));

  $Value? _setBaselineWindow(
          Runtime runtime, Object? r, Object? s, Object? c) =>
      _async(runtime,
          bridge.setBaselineWindow(_asInt(_arg(r, s, c, 0), 'baseline window')));

  $Value? _setPollInterval(Runtime runtime, Object? r, Object? s, Object? c) =>
      _async(runtime,
          bridge.setPollInterval((_arg(r, s, c, 0) as num).toDouble()));

  $Value? _setAlertsEnabled(Runtime runtime, Object? r, Object? s, Object? c) =>
      _async(runtime, bridge.setAlertsEnabled(_arg(r, s, c, 0) as bool));

  $Value? _setRadioEnabled(Runtime runtime, Object? r, Object? s, Object? c) =>
      _async(
        runtime,
        bridge.setRadioEnabled(
          _asInt(_arg(r, s, c, 0), 'radio index'),
          _arg(r, s, c, 1) as bool,
        ),
      );

  $Value? _startMonitoring(Runtime runtime, Object? r, Object? s, Object? c) {
    bridge.startMonitoring();
    return null;
  }

  $Value? _stopMonitoring(Runtime runtime, Object? r, Object? s, Object? c) {
    bridge.stopMonitoring();
    return null;
  }

  $Value? _speakTest(Runtime runtime, Object? r, Object? s, Object? c) {
    bridge.speakTest();
    return null;
  }

  $Value? _dipThreshold(Runtime runtime, Object? r, Object? s, Object? c) =>
      $double(bridge.dipThreshold());

  $Value? _wifiDipThresholdDb(
          Runtime runtime, Object? r, Object? s, Object? c) =>
      $double(bridge.wifiDipThresholdDb());

  $Value? _polling(Runtime runtime, Object? r, Object? s, Object? c) =>
      $bool(bridge.polling());

  $Value? _alertsEnabled(Runtime runtime, Object? r, Object? s, Object? c) =>
      $bool(bridge.alertsEnabled());

  $Value? _setting(Runtime runtime, Object? r, Object? s, Object? c) =>
      _box(bridge.setting(_arg(r, s, c, 0) as String));

  $Value? _status(Runtime runtime, Object? r, Object? s, Object? c) =>
      $String(bridge.status());

  static $Value? _box(Object? v) {
    if (v == null) return null;
    if (v is bool) return $bool(v);
    if (v is int) return $int(v);
    if (v is double) return $double(v);
    if (v is String) return $String(v);
    return $String('$v');
  }
}

// ------------------------------------------------------------------
// Command: one confirmed run_dart action = one undoable command.
// ------------------------------------------------------------------

/// The undoable command for a validated `run_dart` action.
/// apply() runs the snippet through the executor; a failed run
/// changes nothing and pushes nothing onto the undo stack (the
/// controller only pushes commands whose [changed] is true).
/// revert() restores the pre-run snapshot the executor captured.
class RunDartChatCommand extends ChatCommand {
  RunDartChatCommand(this._surface, this._executor, this._code,
      {this.scope});

  final ChatActionSurface _surface;
  final ChatCodeExecutor _executor;
  final String _code;

  /// Skill scope when a pack triggered this run; null for
  /// operator-initiated runs (unscoped, unchanged).
  final ChatCodeScope? scope;

  ChatCodeExecResult? _result;

  @override
  String get description => 'Run Dart code';

  @override
  String get undoDescription => 'Undo the code run';

  @override
  Future<String> apply() async {
    final result =
        await _executor.run(_code, ChatCodeBridge(_surface, scope: scope));
    _result = result;
    if (!result.success) {
      changed = false;
      return result.reply;
    }
    changed = result.changed;
    return result.reply;
  }

  @override
  Future<String> revert() async {
    final before = _result?.before;
    if (before == null) return 'Nothing to undo.';
    await ChatCodeBridge(_surface).restore(before);
    return 'Undone — settings restored to before the code ran.';
  }
}

/// Build the undoable command for a validated `run_dart` action.
/// When the executor reports itself unavailable, the command still
/// builds — applying it answers honestly and runs nothing (the
/// same shape as every other no-op command).
ChatCommand buildRunDartCommand(
  String code,
  ChatActionSurface surface,
  ChatCodeExecutor executor, {
  ChatCodeScope? scope,
}) =>
    RunDartChatCommand(surface, executor, code, scope: scope);
