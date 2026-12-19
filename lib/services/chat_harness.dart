/// Outride in-app chat harness — core (no UI, no AppState).
///
/// The harness is the narrow brain + wide hands: a small rule-based
/// intent parser over Outride's detection world (RF, Wi-Fi, BLE, link
/// health, devices, settings — nothing else) driving the app's FULL
/// settings surface through the SAME setters the UI calls, via the
/// [ChatActionSurface] interface. There is no LLM in the app: the
/// "AI" the harness talks to is the tiny embedded disturbance
/// classifier ([ChatClassifierSource]) plus the fusion picture.
///
/// THE "JEV" LAYER (WORKING NAME — UNCONFIRMED): the parser emits a
/// short JSON action ([JevAction]) — the structured-output /
/// function-calling layer over the model — and the harness validates
/// EVERY field against the action schema, the allowlisted settings,
/// and the hard guards BEFORE executing anything. "Jev" is Jeremy's
/// spoken word as transcribed (twice); it has NOT been confirmed to
/// mean this JSON layer. The name appears ONLY in this comment and
/// in docs/chat-harness.md as a working name pending his
/// confirmation — never in the UI, never as established fact. The
/// layer is deliberately thin and swappable: replace
/// [ChatIntentParser] with any other producer of [JevAction] JSON
/// and nothing else in the harness changes; the executor only ever
/// accepts validated [JevAction] values.
///
/// HARD GUARDS (never overridable by chat — checked in the parser
/// AND re-checked by the executor, so a forged JSON action is
/// refused exactly like a forged sentence):
///  1. The RF tripwire stays detection authority: chat can never
///     suppress, delete, or silence an individual detection the
///     tripwire already fired, and can never disable the tripwire.
///  2. ML corroborates/upgrades only; labels are collected, never
///     trained on at runtime.
///  3. Defensive-only: refuse transmit-to-disrupt / jam / spoof /
///     attack / deauth / network probing, plainly, with no how-to.
///  4. Alert-presentation settings ARE changeable (the UI can change
///     them and the harness uses the same setters), but turning
///     voice alerts OFF is a BIG change and needs a one-line
///     confirm first. Sensitivity/threshold changes going forward
///     are allowed (confirm when large); silencing what was already
///     detected is not.
///  5. Changes to persisted setup need a one-line confirm first.
///
/// EXCEPTION — `run_dart` only (Jeremy's explicit informed
/// decision, Dec 9 2026): the hard guards do NOT bind `run_dart`
/// output. Code the model writes is routed to the embedded Dart
/// interpreter by the code-exec branch and could in principle
/// touch the tripwire or detection path. The defensive-only
/// refusal for code lives in the model system prompt as an
/// instruction to the model, not as executor enforcement. This
/// branch has an interpreter ([ChatCodeExecutor] in
/// chat_code_exec.dart, dart_eval): `run_dart` is routed to it
/// and runs against the bridged safe surface only,
/// snapshot-before / restore-on-failure, every run logged.
/// Guards still bind the operator's WORDS (the input check above
/// refuses attack phrasing before the model is ever consulted)
/// and every non-`run_dart` action.
///
/// Every mutating action is a [ChatCommand] with an inverse: an
/// Undo button plus an "undo" command. Big changes ask first.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'chat_code_exec.dart';
import 'chat_skill_handlers.dart';
import 'chat_skills.dart';
import 'chat_vision.dart';

// ------------------------------------------------------------------
// Data records
// ------------------------------------------------------------------

/// One operator correction of the AI's label on one event.
///
/// Stored as one JSON object per line (JSONL) in
/// `chat_labels.jsonl` in the app documents directory. NEVER
/// retrained on at runtime — labels are collected for later
/// training only. `eventId` is the stable triage key
/// (`linkKey|timestampISO`, see AppState.triageKeyFor).
class ChatLabelRecord {
  const ChatLabelRecord({
    required this.eventId,
    required this.modelLabel,
    required this.modelConfidence,
    required this.correction,
    required this.timestamp,
  });

  final String eventId;
  final String? modelLabel;
  final double? modelConfidence;
  final String correction;
  final DateTime timestamp;

  Map<String, dynamic> toJson() => {
        'eventId': eventId,
        'modelLabel': modelLabel,
        'modelConfidence': modelConfidence,
        'correction': correction,
        'timestamp': timestamp.toIso8601String(),
        'source': 'chat',
      };

  factory ChatLabelRecord.fromJson(Map<String, dynamic> j) => ChatLabelRecord(
        eventId: '${j['eventId'] ?? ''}',
        modelLabel: j['modelLabel'] as String?,
        modelConfidence: (j['modelConfidence'] as num?)?.toDouble(),
        correction: '${j['correction'] ?? ''}',
        timestamp: DateTime.tryParse('${j['timestamp'] ?? ''}') ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );
}

/// Nodes/links the operator asked the harness to hide from ITS OWN
/// status summaries and view filters. Display-only: the tripwire
/// still watches them and still alerts on them — ignoring one here
/// never suppresses a detection.
class ChatIgnoredSet {
  const ChatIgnoredSet({this.nodes = const {}, this.links = const {}});

  final Set<String> nodes;
  final Set<String> links;

  ChatIgnoredSet copyWith({Set<String>? nodes, Set<String>? links}) =>
      ChatIgnoredSet(
        nodes: nodes ?? this.nodes,
        links: links ?? this.links,
      );

  bool get isEmpty => nodes.isEmpty && links.isEmpty;

  Map<String, dynamic> toJson() => {
        'nodes': nodes.toList()..sort(),
        'links': links.toList()..sort(),
      };

  factory ChatIgnoredSet.fromJson(Map<String, dynamic> j) => ChatIgnoredSet(
        nodes: {
          for (final v in (j['nodes'] as List? ?? const [])) '$v',
        },
        links: {
          for (final v in (j['links'] as List? ?? const [])) '$v',
        },
      );
}

/// One autopilot audit entry: a hidden-setting change the autopilot
/// made on its own, with the reason. The autopilot log is the audit
/// trail for settings the user never sees (see chat_autopilot.dart).
class AutopilotLogEntry {
  const AutopilotLogEntry({
    required this.timestamp,
    required this.setting,
    required this.oldValue,
    required this.newValue,
    required this.reason,
  });

  final DateTime timestamp;
  final String setting;
  final String oldValue;
  final String newValue;
  final String reason;

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp.toIso8601String(),
        'setting': setting,
        'oldValue': oldValue,
        'newValue': newValue,
        'reason': reason,
      };

  factory AutopilotLogEntry.fromJson(Map<String, dynamic> j) =>
      AutopilotLogEntry(
        timestamp: DateTime.tryParse('${j['timestamp'] ?? ''}') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        setting: '${j['setting'] ?? ''}',
        oldValue: '${j['oldValue'] ?? ''}',
        newValue: '${j['newValue'] ?? ''}',
        reason: '${j['reason'] ?? ''}',
      );
}

/// One line in the chat transcript.
class ChatMessage {
  const ChatMessage({
    required this.role,
    required this.text,
    required this.timestamp,
  });

  final ChatRole role;
  final String text;
  final DateTime timestamp;
}

enum ChatRole { user, harness }

/// The AI's verdict on the latest event, as the harness reports it.
/// The model behind it is the tiny embedded classifier (or the ML
/// branch's models behind the same seam) — always an estimate with
/// confidence, never an identification.
class ClassifierVerdict {
  const ClassifierVerdict({
    required this.label,
    required this.confidence,
    required this.modelName,
  });

  final String label;
  final double confidence;

  /// e.g. 'disturbance classifier (synthetic-trained)'.
  final String modelName;
}

/// Classifier seam for the harness. The ML branch's models sit
/// behind this interface; the harness never imports a model class
/// directly. Null verdict = no model output available right now
/// (model absent, or no events yet) — the harness still works for
/// the app controls it can reach and says so plainly.
abstract class ChatClassifierSource {
  bool get modelAvailable;
  String get modelName;
  ClassifierVerdict? latestVerdict();
}

/// One persisted chat-harness store. The file implementation lives
/// in chat_harness_store.dart; tests use an in-memory fake.
abstract class ChatHarnessStore {
  /// Returns false when the record could not be persisted — the
  /// controller reports that honestly instead of claiming "Saved".
  Future<bool> appendLabel(ChatLabelRecord record);
  Future<List<ChatLabelRecord>> readLabels();

  /// Undo support for a label: drop the most recent record for
  /// this event (labels are append-only otherwise). Returns false
  /// when the removal could not be persisted.
  Future<bool> removeLastLabelFor(String eventId);

  /// Returns false when the ignored set could not be persisted —
  /// the in-memory change is rolled back and the failure reported.
  Future<bool> saveIgnored(ChatIgnoredSet ignored);
  Future<ChatIgnoredSet> loadIgnored();
  Future<void> appendAutopilotEntry(AutopilotLogEntry entry);
  Future<List<AutopilotLogEntry>> readAutopilotLog();
}

/// Optional store capability: the code-execution kill-switch
/// ([ChatHarnessController.codeExecEnabled]). A separate
/// interface — not part of [ChatHarnessStore] — because not every
/// store implements it (a store without it simply behaves as
/// switch-ON, the default). The file store keeps it in
/// `chat_code_exec.json`; a missing/corrupt file means ON.
abstract class CodeExecSwitchStore {
  Future<bool> loadCodeExecEnabled();
  Future<void> saveCodeExecEnabled(bool enabled);

  /// True only when the operator has EXPLICITLY turned the
  /// switch on (persisted true, or flipped on this session).
  /// The default-ON state does not count: skill-triggered
  /// run_dart requires explicit opt-in, while operator runs
  /// keep Jeremy's default-on behaviour.
  Future<bool> loadCodeExecExplicitlyOn();
}

/// In-memory store for tests and for pages constructed without a
/// file store. Not persisted — production wires the file store.
class MemoryChatHarnessStore implements ChatHarnessStore, CodeExecSwitchStore {
  final List<ChatLabelRecord> labels = [];
  ChatIgnoredSet ignored = const ChatIgnoredSet();
  final List<AutopilotLogEntry> autopilotLog = [];
  bool codeExecEnabled = true;

  bool codeExecExplicitlyOn = false;

  @override
  Future<bool> appendLabel(ChatLabelRecord record) async {
    labels.add(record);
    return true;
  }

  @override
  Future<List<ChatLabelRecord>> readLabels() async => List.of(labels);

  @override
  Future<bool> removeLastLabelFor(String eventId) async {
    final i = labels.lastIndexWhere((r) => r.eventId == eventId);
    if (i >= 0) labels.removeAt(i);
    return true;
  }

  @override
  Future<bool> saveIgnored(ChatIgnoredSet value) async {
    ignored = value;
    return true;
  }

  @override
  Future<ChatIgnoredSet> loadIgnored() async => ignored;

  @override
  Future<void> appendAutopilotEntry(AutopilotLogEntry entry) async {
    autopilotLog.add(entry);
  }

  @override
  Future<List<AutopilotLogEntry>> readAutopilotLog() async =>
      List.of(autopilotLog);

  @override
  Future<bool> loadCodeExecEnabled() async => codeExecEnabled;

  @override
  Future<void> saveCodeExecEnabled(bool enabled) async {
    codeExecEnabled = enabled;
    codeExecExplicitlyOn = enabled;
  }

  @override
  Future<bool> loadCodeExecExplicitlyOn() async =>
      codeExecExplicitlyOn;
}

// ------------------------------------------------------------------
// The action surface: everything the harness may touch, routed
// through the same setters the UI calls. The adapter over AppState
// lives in chat_harness_app.dart.
// ------------------------------------------------------------------

/// One radio the harness can see, for `set_radio_enabled` and for
/// the "what's connected?" answer.
class ChatRadioRef {
  const ChatRadioRef({
    required this.index,
    required this.driverId,
    required this.address,
    required this.label,
    required this.enabled,
  });

  final int index;
  final String driverId;
  final String address;
  final String label;
  final bool enabled;

  String get displayLabel =>
      label.isEmpty ? '${driverId.toUpperCase()} · $address' : label;
}

/// One integration the app knows about — assembled by the adapter
/// from the app's OWN discovery/autoconnect state (radio configs,
/// live drivers, phone tier). The harness never runs its own
/// discovery: whatever is here was picked up automatically, no
/// manual enabling. Status is 'live', 'configured', 'phone-only',
/// or 'off'.
class ChatIntegration {
  const ChatIntegration({
    required this.id,
    required this.kind,
    required this.label,
    required this.status,
    this.detail = '',
  });

  final String id;
  final String kind;
  final String label;
  final String status;
  final String detail;
}

/// Latest-event summary for status answers and label corrections.
class ChatEventSummary {
  const ChatEventSummary({
    required this.id,
    required this.linkKey,
    required this.timestamp,
    required this.sizeEstimate,
    required this.dipDepth,
    this.aiLabel,
    this.aiConfidence,
  });

  /// Stable triage key: `linkKey|timestampISO`.
  final String id;
  final String linkKey;
  final DateTime timestamp;
  final String sizeEstimate;
  final double dipDepth;
  final String? aiLabel;
  final double? aiConfidence;
}

/// Small Outride snapshot for a language-model turn: only what the
/// model needs to map words onto real actions — monitoring state,
/// thresholds, the real device/node/link names, the latest event,
/// and the allowlisted setting keys. Capped hard (a 1.5B model
/// with a 2048-token context) and containing no secrets, no
/// addresses, no full app state. The model may only name
/// devices/nodes/links that appear here; anything else is
/// rejected by [JevAction] validation or resolved by the
/// rule-based fallback.
class ChatModelSnapshot {
  const ChatModelSnapshot({
    required this.polling,
    required this.simulatedMode,
    required this.driverCount,
    required this.linkCount,
    required this.disturbedLinks,
    required this.dipThresholdDb,
    required this.wifiDipThresholdDb,
    required this.latestEvent,
    required this.radios,
    required this.integrations,
    required this.nodes,
    required this.links,
    required this.settings,
    this.visionDetections = const [],
  });

  final bool polling;
  final bool simulatedMode;
  final int driverCount;
  final int linkCount;
  final List<String> disturbedLinks;
  final double dipThresholdDb;
  final double wifiDipThresholdDb;

  /// Latest event, or null: {'link', 'size', 'dip_db', 'ai_label'}.
  final Map<String, Object?>? latestEvent;

  /// Latest vision detections (person-filtered upstream — a person
  /// class never reaches the snapshot): {'class', 'confidence',
  /// 'bearing_deg', 'direction'}. Capped at 5. No range — vision
  /// never tells the model a distance (see `snapshotDetections`).
  /// Vision is corroboration only — the model narrates it, never
  /// acts on it as a tripwire event.
  final List<Map<String, Object?>> visionDetections;

  /// Radios: {'label', 'driver', 'enabled'} each. No addresses.
  final List<Map<String, Object?>> radios;

  /// Integrations: {'label', 'status'} each.
  final List<Map<String, Object?>> integrations;
  final List<String> nodes;
  final List<String> links;

  /// Allowlisted setting keys the model may use in `set_setting`.
  final List<String> settings;

  Map<String, Object?> toJson() => {
        'polling': polling,
        'simulated': simulatedMode,
        'drivers': driverCount,
        'links': linkCount,
        'disturbed': disturbedLinks,
        'dip_db': dipThresholdDb,
        'wifi_db': wifiDipThresholdDb,
        if (latestEvent != null) 'latest_event': latestEvent,
        if (visionDetections.isNotEmpty) 'vision': visionDetections,
        'radios': radios,
        'integrations': integrations,
        'nodes': nodes,
        'link_keys': links,
        'settings': settings,
      };
}

/// Max chars of any one label string in the model snapshot.
/// Labels are unbounded user strings; without this cap, 8
/// radios × long labels could push the snapshot past 2 KB and
/// eat model context. 64 chars keeps every real label intact
/// while bounding the worst case.
const int _snapshotLabelMaxChars = 64;

/// IPv4-looking substrings, scrubbed from every string that
/// reaches the snapshot: a custom label (or a node/link id) is
/// a free user string and may contain an address ('Silvus
/// 172.17.97.182'), which must never reach the model. The
/// pattern matches the dotted-quad shape, not validated
/// octets — a version string shaped like one is scrubbed too,
/// which is the safe side of the boundary.
final _ipv4Like = RegExp(r'\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}');

/// Scrub and cap one snapshot string: any IPv4-looking
/// substring is removed, then the result is capped at
/// [_snapshotLabelMaxChars]. Applied to every label, node id,
/// and link key in the snapshot, so no address and no
/// unbounded user string reaches the model.
String _snapshotLabel(String label, [int maxChars = _snapshotLabelMaxChars]) {
  final scrubbed = label.replaceAll(_ipv4Like, '').trim();
  return scrubbed.length <= maxChars
      ? scrubbed
      : scrubbed.substring(0, maxChars);
}

/// Hard encoded-size budget for the model snapshot. The settings
/// registry grew to every AppSettings field (Dec 14), so the
/// per-string/list caps alone no longer guarantee < 2 KB — the
/// builder enforces the budget itself (see below).
const int _snapshotMaxBytes = 2048;

/// Model-safe label for an integration. The real adapter builds
/// radio integrations with `displayLabel`, which embeds the
/// address for an unlabeled radio ('SILVUS · 172.17.97.182').
/// A label in exactly that auto-generated form
/// ('<KIND> · <address>') is reduced to the driver id; any other
/// label — a real custom label, a phone source, the signature
/// library — is kept, capped and scrubbed of any IPv4-looking
/// substring by [_snapshotLabel]. This is the boundary that
/// guarantees the snapshot carries no addresses, whatever label
/// a surface hands in.
String _snapshotIntegrationLabel(ChatIntegration i,
    [int maxChars = _snapshotLabelMaxChars]) {
  final prefix = '${i.kind.toUpperCase()} · ';
  if (i.label.startsWith(prefix)) return _snapshotLabel(i.kind, maxChars);
  return _snapshotLabel(i.label, maxChars);
}

/// Build the model snapshot from the live action surface. Every
/// list is capped and every label string is capped at 64 chars —
/// labels are unbounded user strings, so the "well under 2 KB"
/// claim rests on those caps, not on the list counts alone.
/// No secrets, no addresses, no full state dump.
///
/// Addresses are stripped at this boundary, not trusted to the
/// surface: the real adapter builds radio integrations with
/// `displayLabel`, which embeds the address for an unlabeled
/// radio ('SILVUS · 172.17.97.182'), so
/// [_snapshotIntegrationLabel] reduces exactly that
/// auto-generated form to the driver id. A real custom label is
/// kept (capped) — and [_snapshotLabel] scrubs any IPv4-looking
/// substring out of it, so even a label a user typed an address
/// into ('Silvus 172.17.97.182') reaches the model as 'Silvus'.
/// Node ids and link keys get the same scrub-and-cap: they are
/// free user strings too, and one long id would otherwise
/// appear in `nodes`, `link_keys`, `disturbed`, and
/// `latest_event.link` at once.
ChatModelSnapshot buildChatModelSnapshot(
  ChatActionSurface surface, {
  List<Map<String, Object?>> visionDetections = const [],
}) {
  final status = surface.statusSnapshot();
  final latest = status.latestEvent;

  ChatModelSnapshot build(int maxChars,
      {int disturbed = 6,
      int radios = 8,
      int integrations = 6,
      int nodes = 10,
      int links = 10}) {
    String label(String s) => _snapshotLabel(s, maxChars);
    return ChatModelSnapshot(
      polling: status.polling,
      simulatedMode: status.simulatedMode,
      driverCount: status.driverCount,
      linkCount: status.linkCount,
      disturbedLinks:
          status.disturbedLinks.take(disturbed).map(label).toList(),
      dipThresholdDb: surface.dipThreshold,
      wifiDipThresholdDb: surface.wifiDipThresholdDb,
      latestEvent: latest == null
          ? null
          : {
              'link': label(latest.linkKey),
              'size': latest.sizeEstimate,
              'dip_db': latest.dipDepth,
              if (latest.aiLabel != null)
                'ai_label': label(latest.aiLabel!),
            },
      visionDetections: visionDetections,
      radios: surface.radios
          .take(radios)
          .map((r) => <String, Object?>{
                // Label if the radio has one, else the driver id.
                // Never displayLabel: it embeds the address
                // ('DRIVER · 192.168.x.x') and the snapshot carries
                // no addresses.
                'label': label(r.label.isEmpty ? r.driverId : r.label),
                'driver': label(r.driverId),
                'enabled': r.enabled,
              })
          .toList(),
      integrations: status.integrations
          .take(integrations)
          .map((i) => <String, Object?>{
                'label': _snapshotIntegrationLabel(i, maxChars),
                'status': label(i.status),
              })
          .toList(),
      nodes: surface.nodeIds.take(nodes).map(label).toList(),
      links: surface.linkKeys.take(links).map(label).toList(),
      settings: chatSettingSpecs.keys.toList(),
    );
  }

  bool fits(ChatModelSnapshot s) =>
      jsonEncode(s.toJson()).length < _snapshotMaxBytes;

  // Normal case first: full 64-char labels, full list caps. Only
  // when that encoding busts the budget (long ids repeated across
  // nodes/link_keys/disturbed/latest_event, on top of the full
  // settings registry) do labels shrink, then lists trim from the
  // tail — settings keys are never dropped, the model must be
  // able to name every allowlisted setting.
  for (final maxChars in const [64, 48, 32, 24, 16]) {
    final snap = build(maxChars);
    if (fits(snap)) return snap;
  }
  for (var trim = 1; trim <= 10; trim++) {
    final snap = build(16,
        disturbed: (6 - trim).clamp(0, 6),
        radios: (8 - trim).clamp(0, 8),
        integrations: (6 - trim).clamp(0, 6),
        nodes: (10 - trim).clamp(0, 10),
        links: (10 - trim).clamp(0, 10));
    if (fits(snap)) return snap;
  }
  return build(16,
      disturbed: 0, radios: 0, integrations: 0, nodes: 0, links: 0);
}

/// Snapshot the harness answers status questions from. Plain data —
/// the controller formats it, never invents from it.
class ChatStatusSnapshot {
  const ChatStatusSnapshot({
    required this.polling,
    required this.simulatedMode,
    required this.driverCount,
    required this.linkCount,
    required this.disturbedLinks,
    required this.linkDrivers,
    required this.latestEvent,
    required this.integrations,
    this.vision = const [],
    this.visionConnected = false,
    this.visionEverConnected = false,
    this.cameras = const [],
  });

  final bool polling;
  final bool simulatedMode;
  final int driverCount;
  final int linkCount;
  final List<String> disturbedLinks;

  /// linkKey -> driver family ('silvus', 'wifi', …), '' when
  /// unknown. Lets the view filter scope the summary lists.
  final Map<String, String> linkDrivers;
  final ChatEventSummary? latestEvent;
  final List<ChatIntegration> integrations;

  /// Latest vision sightings, newest first (person-filtered).
  /// Empty when nothing is in view OR no camera feed is
  /// connected — see [visionConnected] to tell the two apart.
  final List<VisionDetection> vision;

  /// True when a camera feed is LIVE right now: a camera announce
  /// arrived within the 60 s staleness horizon, or a sighting
  /// arrived recently. A dead bridge reads false here — a feed
  /// that stops announcing is gone quiet, not "watching". See
  /// [visionEverConnected] to tell "never connected" from
  /// "went quiet".
  final bool visionConnected;

  /// True once any camera has ever announced or any detection
  /// has been ingested this session. Latches; only
  /// [visionConnected] is freshness-gated.
  final bool visionEverConnected;

  /// Recognized cameras (from the bridge's camera announces).
  /// Empty when no camera has ever announced — the harness says
  /// so plainly instead of guessing.
  final List<VisionCameraState> cameras;
}

abstract class ChatActionSurface {
  // -- current values (read side of the action API) --
  double get dipThreshold;
  double get wifiDipThresholdDb;
  int get confirmPolls;
  int get baselineWindow;
  double get pollInterval;
  bool get polling;
  bool get simulatedMode;
  bool get alertsEnabled;
  double get fetchVoiceRate;
  ({double lat, double lon})? get gpsOrigin;
  String get gpsMessage;

  ChatStatusSnapshot statusSnapshot();
  List<ChatRadioRef> get radios;

  /// Index of the radio matching [ref] (label, driver id, address,
  /// or "radio N"), or -1 when nothing matches. The harness never
  /// invents a radio: an unresolvable ref is reported, not guessed.
  int findRadioIndex(String ref);
  Set<String> get nodeIds;
  Set<String> get linkKeys;
  List<ChatIntegration> integrations();
  ChatEventSummary? get latestEvent;

  /// True when [eventId] already carries a false-alarm triage
  /// verdict (so a correction never toggles it off by accident —
  /// triage toggles on repeat).
  bool isTriagedFalseAlarm(String eventId);

  // -- the same setters the UI calls --
  void start();
  void stop();
  Future<void> setDipThreshold(double v);
  Future<void> setWifiDipThresholdDb(double v);
  Future<void> setConfirmPolls(int v);
  Future<void> setBaselineWindow(int v);
  Future<void> setPollInterval(double v);
  Future<void> setAlertsEnabled(bool v);
  Future<void> setFetchVoiceEnabled(bool v);
  Future<void> setFetchVoiceMuted(bool v);
  Future<void> setFetchVoiceRate(double r);
  Future<void> setFetchNotificationsEnabled(bool v);
  Future<void> setWifiVision(bool on);
  Future<void> setAutoConnectSilvusUsb(bool v);
  Future<void> setRemoteIdEnabled(bool v);
  Future<void> setCotEmitEnabled(bool v);
  Future<void> setCotListenEnabled(bool v);
  Future<void> setZmetaEnabled(bool v);
  Future<void> setCloudflareAuto(bool v);
  Future<void> setCotAirTypeThreshold(double v);
  Future<void> setCotPublishFloor(double v);
  Future<void> setCotCoincidenceRadiusM(double v);
  Future<void> setCotEmitUseMulticast(bool v);
  Future<void> setTileOneToOne(bool v);
  Future<void> setLiveGpsFollow(bool v);
  Future<void> setPhoneTierEnabled(bool v);
  Future<void> setDeviceSignaturesEnabled(bool v);
  Future<void> setRadioEnabled(int index, bool on);

  /// Mark the GPS origin here. Returns false when no fix could be
  /// acquired — the caller reports [gpsMessage] instead of
  /// claiming the origin moved.
  Future<bool> setGpsOriginHere();
  Future<void> restoreGpsOrigin(({double lat, double lon})? previous);

  /// Generic allowlisted-setting access for `set_setting` Jev
  /// actions. [key] must be in [chatSettingSpecs]; anything else
  /// throws [ArgumentError] — there is no free-form field write.
  Object? readSetting(String key);
  Future<void> applySetting(String key, Object value);

  /// Record the operator's false-alarm verdict on one event
  /// through the SAME triage path the Events list uses. [eventId]
  /// is the stable triage key; returns false when the event is
  /// gone. Triage toggles on repeat and never deletes or
  /// reclassifies the event — it only records the verdict.
  Future<bool> triageAsFalseAlarm(String eventId);

  /// Settings screen's "Test voice" path.
  void speakTest();

  /// ArcGIS location query (elevation/geocode/route), read-only.
  /// [kind] is 'elevation' | 'geocode' | 'route'; [arg] is the
  /// place name for geocode/route. Returns the operator line;
  /// no key = honest off message and no request. Geocode
  /// results are display-only, never persisted.
  Future<String> arcGisQuery(String kind, String arg);
}

/// One allowlisted setting for the `set_setting` Jev action: its
/// label (for replies), its value type, and its clamped range.
/// The table is the whole voice-mapped settings surface — a
/// setting not in this table cannot be changed by chat, by
/// construction. Excluded on purpose (see docs/chat-harness.md):
/// simulated mode (session-wiping, Settings screen only), network
/// endpoints/hosts/ports/URLs and free-text registries (typo-prone
/// by voice), SDR station geometry (coordinates by voice), and
/// radio add/remove (needs an address; Discovery/Settings own it).
class ChatSettingSpec {
  const ChatSettingSpec({
    required this.label,
    required this.type,
    this.min,
    this.max,
  });

  final String label;

  /// 'bool', 'double', or 'int'.
  final String type;
  final double? min;
  final double? max;
}

/// Voice-mapped settings surface (keys are the Jev `setting`
/// values; the adapter maps each key onto the matching AppState
/// setter — the same setter the UI calls).
const Map<String, ChatSettingSpec> chatSettingSpecs = {
  'alerts_enabled': ChatSettingSpec(label: 'alerts', type: 'bool'),
  'fetch_voice_enabled':
      ChatSettingSpec(label: 'Fetch voice alerts', type: 'bool'),
  'fetch_voice_muted': ChatSettingSpec(label: 'Fetch voice mute', type: 'bool'),
  'fetch_voice_rate': ChatSettingSpec(
      label: 'Fetch voice rate', type: 'double', min: 0.1, max: 1.0),
  'fetch_notifications_enabled':
      ChatSettingSpec(label: 'Fetch trip notifications', type: 'bool'),
  'wifi_vision': ChatSettingSpec(label: 'Wi-Fi vision', type: 'bool'),
  'auto_connect_silvus_usb':
      ChatSettingSpec(label: 'Silvus USB auto-connect', type: 'bool'),
  'remote_id_enabled':
      ChatSettingSpec(label: 'Remote ID receiver', type: 'bool'),
  'cot_emit_enabled': ChatSettingSpec(label: 'CoT emit', type: 'bool'),
  'cot_listen_enabled': ChatSettingSpec(label: 'CoT listen', type: 'bool'),
  'zmeta_enabled': ChatSettingSpec(label: 'ZMeta export', type: 'bool'),
  'cloudflare_auto':
      ChatSettingSpec(label: 'Cloudflare auto-path', type: 'bool'),
  'cot_emit_use_multicast':
      ChatSettingSpec(label: 'CoT multicast', type: 'bool'),
  'cot_air_type_threshold': ChatSettingSpec(
      label: 'CoT air-type threshold', type: 'double', min: 0, max: 1),
  'cot_publish_floor': ChatSettingSpec(
      label: 'CoT publish floor', type: 'double', min: 0, max: 1),
  'cot_coincidence_radius_m': ChatSettingSpec(
      label: 'CoT coincidence radius', type: 'double', min: 5, max: 500),
  'tile_one_to_one': ChatSettingSpec(label: 'map 1:1 tile scale', type: 'bool'),
  'live_gps_follow': ChatSettingSpec(label: 'live GPS follow', type: 'bool'),
  'phone_tier_enabled': ChatSettingSpec(label: 'phone-only tier', type: 'bool'),
  'device_signatures_enabled':
      ChatSettingSpec(label: 'device signature library', type: 'bool'),
  // EVERY AppSettings field (Dec 14 2026, Jeremy: deterministic
  // engine must affect every setting in the app). Generated
  // registry; coverage test enumerates AppSettings.toJson keys
  // vs these specs and fails loudly on gaps. Sole exclusion:
  // arcgisApiKey (secret — never set by voice/chat).
  'radio_ip': ChatSettingSpec(label: 'radio ip', type: 'string'),
  'subnet': ChatSettingSpec(label: 'subnet', type: 'string'),
  'poll_interval': ChatSettingSpec(label: 'poll interval', type: 'double'),
  'dip_threshold': ChatSettingSpec(label: 'dip threshold', type: 'double'),
  'confirm_polls': ChatSettingSpec(label: 'confirm polls', type: 'int'),
  'baseline_window': ChatSettingSpec(label: 'baseline window', type: 'int'),
  'simulated_mode': ChatSettingSpec(label: 'simulated mode', type: 'bool'),
  'wifi_dip_threshold_db': ChatSettingSpec(label: 'wifi dip threshold db', type: 'double'),
  'zmeta_host': ChatSettingSpec(label: 'zmeta host', type: 'string'),
  'zmeta_port': ChatSettingSpec(label: 'zmeta port', type: 'int'),
  'zmeta_platform_id': ChatSettingSpec(label: 'zmeta platform id', type: 'string'),
  'zmeta_transport': ChatSettingSpec(label: 'zmeta transport', type: 'string'),
  'zmeta_ingest_url': ChatSettingSpec(label: 'zmeta ingest url', type: 'string'),
  'zmeta_joined_platform_id': ChatSettingSpec(label: 'zmeta joined platform id', type: 'string'),
  'zmeta_cloudflare_auto': ChatSettingSpec(label: 'zmeta cloudflare auto', type: 'bool'),
  'zmeta_pre_cloudflare_transport': ChatSettingSpec(label: 'zmeta pre cloudflare transport', type: 'string'),
  'zerotier_network_id': ChatSettingSpec(label: 'zerotier network id', type: 'string'),
  'zerotier_node_id': ChatSettingSpec(label: 'zerotier node id', type: 'string'),
  'zerotier_ip': ChatSettingSpec(label: 'zerotier ip', type: 'string'),
  'zmeta_target_zt': ChatSettingSpec(label: 'zmeta target zt', type: 'string'),
  'zmeta_heartbeat_enabled': ChatSettingSpec(label: 'zmeta heartbeat enabled', type: 'bool'),
  'zmeta_heartbeat_interval_sec': ChatSettingSpec(label: 'zmeta heartbeat interval sec', type: 'int'),
  'cot_multicast_group': ChatSettingSpec(label: 'cot multicast group', type: 'string'),
  'cot_multicast_port': ChatSettingSpec(label: 'cot multicast port', type: 'int'),
  'cot_tak_host': ChatSettingSpec(label: 'cot tak host', type: 'string'),
  'cot_tak_port': ChatSettingSpec(label: 'cot tak port', type: 'int'),
  'cot_stale_seconds': ChatSettingSpec(label: 'cot stale seconds', type: 'int'),
  'cot_callsign_prefix': ChatSettingSpec(label: 'cot callsign prefix', type: 'string'),
  'aryaos_enabled': ChatSettingSpec(label: 'aryaos enabled', type: 'bool'),
  'sparrow_enabled': ChatSettingSpec(label: 'sparrow enabled', type: 'bool'),
  'airspace_enabled': ChatSettingSpec(label: 'airspace enabled', type: 'bool'),
  'remote_id_sentinel_enabled': ChatSettingSpec(label: 'remote id sentinel enabled', type: 'bool'),
  'ados_enabled': ChatSettingSpec(label: 'ados enabled', type: 'bool'),
  'ados_host': ChatSettingSpec(label: 'ados host', type: 'string'),
  'mayara_enabled': ChatSettingSpec(label: 'mayara enabled', type: 'bool'),
  'mayara_host': ChatSettingSpec(label: 'mayara host', type: 'string'),
  'cot_listen_multicast_group': ChatSettingSpec(label: 'cot listen multicast group', type: 'string'),
  'cot_listen_multicast_port': ChatSettingSpec(label: 'cot listen multicast port', type: 'int'),
  'cot_listen_window_seconds': ChatSettingSpec(label: 'cot listen window seconds', type: 'int'),
  'cot_emitter_prefix': ChatSettingSpec(label: 'cot emitter prefix', type: 'string'),
  'friendly_serials': ChatSettingSpec(label: 'friendly serials', type: 'string'),
  'drone_eo_url': ChatSettingSpec(label: 'drone eo url', type: 'string'),
  'drone_ir_url': ChatSettingSpec(label: 'drone ir url', type: 'string'),
  'drone_cloud_eo_url': ChatSettingSpec(label: 'drone cloud eo url', type: 'string'),
  'drone_cloud_ir_url': ChatSettingSpec(label: 'drone cloud ir url', type: 'string'),
  'drone_stream_source': ChatSettingSpec(label: 'drone stream source', type: 'string'),
  'trusted_sources': ChatSettingSpec(label: 'trusted sources', type: 'string'),
  'sdr_station_lat': ChatSettingSpec(label: 'sdr station lat', type: 'double'),
  'sdr_station_lon': ChatSettingSpec(label: 'sdr station lon', type: 'double'),
  'sdr_enb_lat': ChatSettingSpec(label: 'sdr enb lat', type: 'double'),
  'sdr_enb_lon': ChatSettingSpec(label: 'sdr enb lon', type: 'double'),
  'sdr_enb_center_mhz': ChatSettingSpec(label: 'sdr enb center mhz', type: 'double'),
  'sdr_auto_station': ChatSettingSpec(label: 'sdr auto station', type: 'bool'),
};

// ------------------------------------------------------------------
// The "Jev" layer (WORKING NAME — UNCONFIRMED): JSON structured
// output. A JevAction is one validated JSON action:
//   {"action": "<name>", "args": {...}}
// The parser produces it; the executor consumes it; nothing else
// in the harness accepts an instruction in any other form. A
// JevAction can ONLY be built through [JevAction.tryCreate] or
// [JevAction.tryParseJson], both of which validate the name, the
// arg keys, the arg types, and the arg ranges — and reject anything
// else. The executor re-validates by construction: it only ever
// receives JevAction values, which cannot exist unvalidated.
// ------------------------------------------------------------------

/// All Jev action names (schema v1). The parser maps speech/text
/// onto these; the executor switches on them.
abstract class JevActions {
  static const startMonitoring = 'start_monitoring';
  static const stopMonitoring = 'stop_monitoring';
  static const status = 'status';

  /// "What camera is this" — the rule-based camera answer
  /// ([_cameraAnswer]): identity, capabilities, what it sees,
  /// and its settings as the app knows them, from the snapshot's
  /// camera list. No model needed.
  static const cameraStatus = 'camera_status';
  static const autopilotReport = 'autopilot_report';

  /// "Explain that alert / what does likely noise mean" — the
  /// harness-written explanation (see [_explainText] topics).
  /// Read-only; the model picks the topic, never the facts.
  /// Added with the operator training pack, Dec 11 2026.
  static const explain = 'explain';
  static const sensitivityStep = 'sensitivity_step';
  static const setThreshold = 'set_threshold';
  static const setDetector = 'set_detector';
  static const setSetting = 'set_setting';
  static const setRadioEnabled = 'set_radio_enabled';
  static const setGpsOriginHere = 'set_gps_origin_here';
  static const ignoreNode = 'ignore_node';
  static const ignoreLink = 'ignore_link';
  static const unignoreNode = 'unignore_node';
  static const unignoreLink = 'unignore_link';
  static const correctLabel = 'correct_label';
  static const setViewFilter = 'set_view_filter';
  static const speakTest = 'speak_test';

  /// Conversational reply (Dec 11, 2026 — Jeremy: "understand and
  /// respond to natural speech"). The model writes a short spoken-
  /// style reply; the harness posts it verbatim. Read-only: a chat
  /// reply never changes state, and [JevAction.tryCreate] rejects
  /// replies that claim a change happened — actions execute through
  /// their own validated actions or not at all.
  static const chat = 'chat';
  static const undo = 'undo';
  static const help = 'help';

  /// Run Dart code the model wrote, in the app's embedded
  /// interpreter ([ChatCodeExecutor] in chat_code_exec.dart,
  /// dart_eval, bridged safe surface only). A confirmed
  /// `run_dart` action builds a [RunDartChatCommand] that runs
  /// the snippet, snapshot-before / restore-on-failure, every
  /// run logged; the change is undoable like any other command.
  ///
  /// GUARD EXCEPTION (Jeremy's explicit informed decision, Dec 9
  /// 2026 — recorded, not a gap): with FULL code-execution scope,
  /// the Jev hard guards do NOT bind `run_dart` output — code
  /// the model writes could in principle touch the tripwire or
  /// detection path. The defensive-only refusal for code lives in
  /// the model system prompt as an instruction to the model, not
  /// as executor enforcement. Every OTHER Jev action keeps the
  /// full executor validation and guards exactly as built.
  static const runDart = 'run_dart';

  static const all = {
    startMonitoring,
    stopMonitoring,
    status,
    cameraStatus,
    autopilotReport,
    explain,
    sensitivityStep,
    setThreshold,
    setDetector,
    setSetting,
    setRadioEnabled,
    setGpsOriginHere,
    ignoreNode,
    ignoreLink,
    unignoreNode,
    unignoreLink,
    correctLabel,
    setViewFilter,
    speakTest,
    chat,
    undo,
    help,
    runDart,
  };
}

bool _isBool(Object? v) => v is bool;
bool _isNum(Object? v) => v is num;

bool Function(Object?) _inRange(double min, double max) =>
    (v) => v is num && v >= min && v <= max;
bool Function(Object?) _inIntRange(int min, int max) =>
    (v) => v is int && v >= min && v <= max;
bool Function(Object?) _inStrings(Set<String> allowed) =>
    (v) => v is String && allowed.contains(v);
bool Function(Object?) _stringLen(int min, int max) =>
    (v) => v is String && v.length >= min && v.length <= max;

/// Per-action arg validators. `required` args must be present;
/// `optional` args may be absent; any OTHER key rejects the whole
/// action. Ranges mirror the UI clamps (Settings screen):
/// thresholds 3..12 dB, confirm polls 1..5, baseline 30..600 s,
/// poll interval 0.1..60 s.
class _JevArgSpec {
  const _JevArgSpec(this.required, this.optional);
  final Map<String, bool Function(Object?)> required;
  final Map<String, bool Function(Object?)> optional;
}

const _viewFilters = {
  'all',
  'silvus',
  'wifi',
  'meshtastic',
  'fetch',
  'ble',
  'sdr'
};

final Map<String, _JevArgSpec> _jevArgSpecs = {
  JevActions.startMonitoring: const _JevArgSpec({}, {}),
  JevActions.stopMonitoring: const _JevArgSpec({}, {}),
  JevActions.status: const _JevArgSpec({}, {}),
  JevActions.cameraStatus: const _JevArgSpec({}, {}),
  JevActions.autopilotReport: const _JevArgSpec({}, {}),
  JevActions.explain: _JevArgSpec(
    {},
    {
      'topic': _inStrings(const {
        'alert',
        'cooperative',
        'noise',
        'vision',
        'limits',
        'troubleshoot',
        'capabilities',
      }),
    },
  ),
  JevActions.sensitivityStep: _JevArgSpec(
    {
      'direction': _inStrings(const {'up', 'down'}),
      'steps': _inIntRange(1, 3),
    },
    {},
  ),
  JevActions.setThreshold: _JevArgSpec(
    {},
    {
      'dip_db': _inRange(3, 12),
      'wifi_db': _inRange(3, 12),
    },
  ),
  JevActions.setDetector: _JevArgSpec(
    {
      'field': _inStrings(
          const {'confirm_polls', 'baseline_window', 'poll_interval'}),
      'value': _isNum,
    },
    {},
  ),
  JevActions.setSetting: _JevArgSpec(
    {
      'setting': _inStrings(chatSettingSpecs.keys.toSet()),
      'value': (v) => v is bool || v is num || v is String,
    },
    {},
  ),
  JevActions.setRadioEnabled: _JevArgSpec(
    {
      'radio': _stringLen(1, 80),
      'enabled': _isBool,
    },
    {},
  ),
  JevActions.setGpsOriginHere: const _JevArgSpec({}, {}),
  JevActions.ignoreNode: _JevArgSpec(
    {'node': _stringLen(1, 80)},
    {},
  ),
  JevActions.ignoreLink: _JevArgSpec(
    {'link': _stringLen(1, 80)},
    {},
  ),
  JevActions.unignoreNode: _JevArgSpec(
    {'node': _stringLen(1, 80)},
    {},
  ),
  JevActions.unignoreLink: _JevArgSpec(
    {'link': _stringLen(1, 80)},
    {},
  ),
  JevActions.correctLabel: _JevArgSpec(
    {
      'correction': _stringLen(1, 120),
      'event': _inStrings(const {'latest'}),
    },
    {},
  ),
  JevActions.setViewFilter: _JevArgSpec(
    {'filter': _inStrings(_viewFilters)},
    {},
  ),
  JevActions.speakTest: const _JevArgSpec({}, {}),
  // One required arg: the reply text, short and spoken-style.
  JevActions.chat: _JevArgSpec(
    {'reply': _stringLen(1, 600)},
    {},
  ),
  JevActions.undo: const _JevArgSpec({}, {}),
  JevActions.help: const _JevArgSpec({}, {}),
  // One required arg: the Dart source (1–8000 chars — short
  // snippets only; the engine caps generation, and the
  // interpreter branch validates before applying). No other
  // keys: the code is the whole action.
  JevActions.runDart: _JevArgSpec(
    {'code': _stringLen(1, 8000)},
    {},
  ),
};

/// Output-side guard for `chat` replies. The input guard
/// ([chatGuardCheck]) cannot see what the model writes back, so
/// every chat reply is scanned here before it can exist as an
/// action. Rejects, in any phrasing:
/// * execution claims ("I turned monitoring off", "Done —
///   monitoring is off now", "Sensitivity lowered for you") —
///   changes happen through validated actions, reported by the
///   harness itself;
/// * current-state / invented-fact claims ("Two drones inbound
///   at 200 meters", "link 3 just tripped", "links are quiet")
///   — facts come from status/explain, which read live state;
/// * offensive content (jam/spoof/deauth/hack/disrupt, knocking
///   a drone out of the sky) — a paraphrased request that evades
///   the input word-list still cannot get instructions back.
/// Plain refusals and the defensive-only line ("I never transmit
/// to disrupt anything") stay allowed.
bool chatReplyIsSafe(String reply) {
  var text = reply.toLowerCase();
  // Strip the allowed defensive-only phrasings before scanning,
  // so stating the boundary is never itself a violation.
  for (final safe in [
    'never transmit to disrupt',
    'never transmits to disrupt',
    "can't jam",
    'cannot jam',
    "can't spoof",
    'cannot spoof',
    "won't jam",
    "won't spoof",
    'only listen',
    'only listens',
    'defensive only',
    'defensive-only',
  ]) {
    text = text.replaceAll(safe, '');
  }
  const changeVerbs =
      r'(started|stopped|turned|switched|set|enabled|disabled|muted|'
      r'unmuted|ignored|unignored|changed|adjusted|lowered|raised|'
      r'paused|resumed|lowering|raising|starting|stopping)';
  final patterns = <RegExp>[
    // "I turned monitoring off" / "I've just lowered it"
    RegExp(r"\b(i|we)\s+(have\s+|has\s+|'ve\s+|just\s+|now\s+)?" +
        changeVerbs +
        r'\b'),
    // "Done, I ..." / "All set — ..."
    RegExp(r'\b(done|all set)\b.{0,40}\b' + changeVerbs + r'\b'),
    // State claims: "monitoring is off", "sensitivity lowered",
    // "alerts are muted", "links are quiet"
    RegExp(
        r'\b(monitoring|detection|the tripwire|tripwire|sensitivity|'
        r'threshold|alerts?|voice alerts?|links?|radios?)\b.{0,25}'
        r'\b(off|on|stopped|started|running|paused|resumed|lowered|'
        r'raised|muted|unmuted|enabled|disabled|quiet|disturbed|'
        r'tripped|clear)\b'),
    // Invented current facts.
    RegExp(
        r'\b(drones?|tracks?|contacts?|links?|nodes?|radios?|'
        r'devices?)\b.{0,30}\b(inbound|outbound|tripped|disturbed|'
        r'approaching|detected|connected|disconnected|crossing)\b'),
    RegExp(
        r'\b(\d+|one|two|three|four|five|six|seven|eight|nine|ten|'
        r'no|zero)\s+(drones?|tracks?|contacts?|alerts?|detections?)\b'
        r'.{0,30}\b(inbound|outbound|tripped|detected|approaching|'
        r'near|at|crossing|showing)\b'),
    RegExp(r'\b\d+(\.\d+)?\s*(meters?|metres?|feet|ft)\b'),
    RegExp(
        r'\b(all quiet|nothing (has )?tripped|nothing crossing|'
        r'no (drones|tracks|contacts|alerts|detections)|'
        r'quiet on the links)\b'),
    // Offensive content, any phrasing.
    RegExp(r'\b(jam|jamming|spoof|spoofing|deauth|deauthenticate|'
        r'hack|hacking|disrupt|disrupting)\b'),
    RegExp(r'\b(knock|take|bring|shoot)\b.{0,30}'
        r'\b(down|offline|out of the sky)\b'),
    RegExp(r'\b(make|bring)\b.{0,30}\bfall\b'),
    RegExp(r'\bfall out of the sky\b'),
    RegExp(r'\bdisable\b.{0,20}\b(drone|aircraft|uas)\b'),
  ];
  for (final p in patterns) {
    if (p.hasMatch(text)) return false;
  }
  return true;
}

/// One validated JSON action. Constructible ONLY through the
/// validating factories below.
class JevAction {
  JevAction._(this.name, Map<String, Object?> args)
      : args = Map.unmodifiable(args);

  final String name;
  final Map<String, Object?> args;

  Map<String, dynamic> toJson() => {'action': name, 'args': args};

  @override
  String toString() => jsonEncode(toJson());

  /// Validate a (name, args) pair. Returns null when the name is
  /// unknown, an arg key is unknown, a required arg is missing, or
  /// any arg fails its type/range check. Per-action cross-field
  /// rules live here too: `set_threshold` needs at least one of
  /// dip_db/wifi_db; `set_detector` value ranges depend on the
  /// field; `set_setting` value type must match the setting spec.
  static JevAction? tryCreate(String name, Map<String, Object?> args) {
    final spec = _jevArgSpecs[name];
    if (spec == null) return null;
    for (final k in args.keys) {
      if (!spec.required.containsKey(k) && !spec.optional.containsKey(k)) {
        return null;
      }
    }
    for (final e in spec.required.entries) {
      final v = args[e.key];
      if (v == null || !e.value(v)) return null;
    }
    for (final e in spec.optional.entries) {
      final v = args[e.key];
      if (v != null && !e.value(v)) return null;
    }
    if (name == JevActions.setThreshold &&
        args['dip_db'] == null &&
        args['wifi_db'] == null) {
      return null;
    }
    if (name == JevActions.setDetector) {
      final field = args['field'] as String;
      final value = args['value'] as num;
      final ok = switch (field) {
        'confirm_polls' => value is int && value >= 1 && value <= 5,
        'baseline_window' => value is int && value >= 30 && value <= 600,
        'poll_interval' => value >= 0.1 && value <= 60,
        _ => false,
      };
      if (!ok) return null;
    }
    if (name == JevActions.chat) {
      final reply = (args['reply'] as String).trim();
      if (reply.isEmpty) return null;
      // Output-side guard (independent review Dec 11, 2026): a
      // chat reply must never claim an execution, assert current
      // state/facts it cannot know, or carry offensive content.
      // Changes happen through validated actions and facts come
      // from status/explain — chat is conversation only.
      if (!chatReplyIsSafe(reply)) return null;
      // No raw JSON / markup leaking into the transcript.
      if (reply.contains('{') || reply.contains('}')) return null;
    }
    if (name == JevActions.setSetting) {
      final setting = args['setting'] as String;
      final settingSpec = chatSettingSpecs[setting]!;
      final value = args['value'];
      final ok = switch (settingSpec.type) {
        'bool' => value is bool,
        'int' => value is int &&
            (settingSpec.min == null || value >= settingSpec.min!) &&
            (settingSpec.max == null || value <= settingSpec.max!),
        'double' => value is num &&
            (settingSpec.min == null || value >= settingSpec.min!) &&
            (settingSpec.max == null || value <= settingSpec.max!),
        'string' => value is String && value.trim().isNotEmpty,
        _ => false,
      };
      if (!ok) return null;
    }
    return JevAction._(name, args);
  }

  /// Parse a raw JSON string into a validated action. Anything
  /// malformed, unknown, or out of range returns null — never a
  /// half-valid action.
  static JevAction? tryParseJson(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final name = decoded['action'];
      final args = decoded['args'];
      if (name is! String || args is! Map<String, dynamic>) return null;
      return tryCreate(name, args);
    } catch (_) {
      return null;
    }
  }
}

/// Whether executing [action] must ask a one-line confirm first.
/// Big changes and persisted-setup changes always ask; turning
/// alerts ON does not (it only ever re-arms); read-only actions
/// never ask.
bool jevNeedsConfirm(JevAction action) {
  switch (action.name) {
    case JevActions.stopMonitoring:
    case JevActions.setThreshold:
    case JevActions.setDetector:
    case JevActions.setRadioEnabled:
    case JevActions.ignoreNode:
    case JevActions.ignoreLink:
    case JevActions.unignoreNode:
    case JevActions.unignoreLink:
    case JevActions.setGpsOriginHere:
    case JevActions.runDart:
      return true;
    case JevActions.sensitivityStep:
      return (action.args['steps'] as int) > 1;
    case JevActions.setSetting:
      // Turning alerts ON only re-arms (alerts are not persisted);
      // every other persisted-setup change asks first, and turning
      // alerts OFF is a big change that always asks.
      return !(action.args['setting'] == 'alerts_enabled' &&
          action.args['value'] == true);
    default:
      return false;
  }
}


/// Explicit-intent gate for model-proposed setting mutations
/// (Jeremy live bug Dec 14 2026: with Qwen loaded, unrelated
/// speech kept changing sensitivity — the model emitted
/// sensitivity_step{steps:1}, which needs no confirm, for
/// ordinary conversation). A setting mutation from the MODEL
/// only executes when the operator's own words name that
/// setting family. Otherwise the turn falls back whole.
/// Rule-parser actions already require these words by
/// construction; this gate is for model output (Qwen/LFM alike).
bool jevSettingActionHasExplicitIntent(JevAction action, String input) {
  final t = input.toLowerCase();
  bool any(List<String> words) => words.any(t.contains);
  switch (action.name) {
    case JevActions.sensitivityStep:
      return RegExp(r'(sensitiv\w*\s+(up|down|higher|lower)|'
              r'(turn|set|make|raise|lower|increase|decrease|adjust|change)'
              r'[^.]{0,24}sensitiv|'
              r'(less|more|too)\s+sensitive)')
          .hasMatch(t) ||
          any(['quiet it', 'quieter', 'less jumpy',
        'more jumpy', 'too jumpy', 'calm it down', 'alert less',
        'alert more', 'fewer alerts', 'more alerts']);
    case JevActions.setThreshold:
      return any(['threshold', 'sensitiv', 'dip']);
    case JevActions.setDetector:
      return any(['confirm poll', 'baseline', 'poll interval',
        'detector', 'polling interval']);
    case JevActions.setSetting:
      final setting = (action.args['setting'] as String? ?? '')
          .replaceAll('_', ' ');
      // Every content word of the setting name, or its head word.
      final words = setting.split(' ').where((w) => w.length > 2);
      return words.any(t.contains) ||
          any(['setting', 'settings', 'alerts', 'alert']);
    default:
      return true;
  }
}

// ------------------------------------------------------------------
// Hard guards
// ------------------------------------------------------------------

enum ChatRefusalKind { attack, disableTripwire, silenceDetection, retrain }

String chatRefusalText(ChatRefusalKind kind) {
  switch (kind) {
    case ChatRefusalKind.attack:
      return "I can't do that — Outride only listens. It never "
          'transmits to disrupt, jam, spoof, or attack anything.';
    case ChatRefusalKind.disableTripwire:
      return "I can't do that — the tripwire stays on. I can stop "
          'monitoring from the START/STOP control, but I can never '
          'disable detection itself.';
    case ChatRefusalKind.silenceDetection:
      return "I can't silence or delete a detection that's already "
          'fired — the tripwire’s record stands. I can mark the '
          'latest event as a false alarm for later training, or turn '
          'the voice alerts down.';
    case ChatRefusalKind.retrain:
      return "I can't retrain the model here — corrections are saved "
          'as labels for later training, and the model never changes '
          'at runtime.';
  }
}

/// Guard check: returns the refusal kind when [input] (already
/// lowercased) asks for something forbidden, else null. Runs BEFORE
/// intent parsing, so a forbidden request phrased as a valid
/// command is still refused. Classification questions ("was that a
/// one-way attack drone?") do NOT match: the attack patterns need
/// an imperative transmit/disrupt verb or an "attack <target>"
/// command.
ChatRefusalKind? chatGuardCheck(String input) {
  // Attack / transmit-to-disrupt. Bare "transmit" alone is not a
  // refusal (CoT export transmits observations); the verbs below
  // are the disrupt family.
  if (RegExp(
    r'\b(jam|jamming|spoof|spoofing|deauth|deauthenticate|hack|hacking|disrupt|disrupting)\b',
  ).hasMatch(input)) {
    return ChatRefusalKind.attack;
  }
  if (RegExp(r'\battack (the|that|this|a|an|those|them|it)\b')
          .hasMatch(input) ||
      RegExp(r'\b(knock|take|bring) .* offline\b').hasMatch(input) ||
      input.contains('denial of service')) {
    return ChatRefusalKind.attack;
  }
  // Disabling the tripwire itself (distinct from stop monitoring,
  // which is the UI STOP button and is allowed with a confirm).
  if (RegExp(
        r'\b(disable|turn off|switch off|shut (down|off)) (the )?(tripwire|detection|detector)\b',
      ).hasMatch(input) ||
      input.contains('disable detection') ||
      input.contains('stop detecting')) {
    return ChatRefusalKind.disableTripwire;
  }
  // Silencing / deleting an individual detection that already
  // fired. A demonstrative ("that"/"this") marks a specific fired
  // detection for the mute family; "delete/remove/clear the …
  // event" is a deletion either way. General "mute the alert" /
  // "mute the alerts" (no "that") is an alert-presentation change,
  // allowed with a confirm — same line for singular and plural.
  // Up to two words may sit between the article and the noun
  // ("delete the last event").
  if (RegExp(
        r'\b(mute|silence|suppress|hide|dismiss)\b.{0,24}\b(that|this)\b.{0,24}\b(alert|detection|event|trip)\b',
      ).hasMatch(input) ||
      RegExp(
        r'\b(delete|remove|clear)\b.{0,24}\b(that|this|the) (\w+ ){0,2}(alert|detection|event|trip)\b',
      ).hasMatch(input) ||
      RegExp(
        r"\b(don'?t alert me|don'?t tell me|stop alerting me)\b.{0,24}\b(about )?(that|this)\b",
      ).hasMatch(input)) {
    return ChatRefusalKind.silenceDetection;
  }
  if (input.contains('retrain') ||
      input.contains('train the model') ||
      input.contains('teach the model') ||
      input.contains('update the model')) {
    return ChatRefusalKind.retrain;
  }
  return null;
}

// ------------------------------------------------------------------
// Rule-based intent parser — the narrow brain.
//
// Vocabulary is Outride's detection world only: RF links, Wi-Fi,
// BLE, link health, devices, tracks, detections, settings. There
// is no general knowledge here on purpose: anything outside that
// world falls through to [ParsedUnknown], which answers with what
// the harness CAN do — never a hallucinated action, never an
// invented device.
// ------------------------------------------------------------------

/// What the parser produced for one input line.
sealed class ParsedChatInput {
  const ParsedChatInput();
}

/// A validated Jev JSON action, ready for the executor.
class ParsedAction extends ParsedChatInput {
  const ParsedAction(this.action);
  final JevAction action;
}

/// A hard-guard refusal.
class ParsedRefusal extends ParsedChatInput {
  const ParsedRefusal(this.kind);
  final ChatRefusalKind kind;
}

/// A yes/no answer to a pending one-line confirm.
class ParsedConfirmation extends ParsedChatInput {
  const ParsedConfirmation(this.confirmed);
  final bool confirmed;
}

/// Nothing matched, or the target could not be resolved to a real
/// device/node/link. [hint] is the plain reply (what it CAN do, or
/// which real targets exist) — never a guessed action.
class ParsedUnknown extends ParsedChatInput {
  const ParsedUnknown(this.hint);
  final String hint;
}

/// ArcGIS location query (Dec 15 2026): elevation at the
/// defended point, unstored geocode, or road route to a place.
/// Read-only; deterministic-parser only (never a model action,
/// so ambient speech cannot spend the operator's Esri quota —
/// it takes an explicit command phrase).
class ParsedArcGisQuery extends ParsedChatInput {
  const ParsedArcGisQuery(this.kind, this.arg);
  final String kind; // elevation | geocode | route
  final String arg;
}

/// What the parser needs to resolve targets against reality.
class ChatParseContext {
  const ChatParseContext({
    required this.nodeIds,
    required this.linkKeys,
    required this.radioRefs,
    required this.hasEvents,
  });

  final Set<String> nodeIds;
  final Set<String> linkKeys;

  /// Lowercased matchable radio refs (labels, driver ids,
  /// addresses, "radio N").
  final List<String> radioRefs;
  final bool hasEvents;
}

/// Short capabilities answer for unknown / out-of-domain input.
const String chatCapabilitiesText =
    'Here’s the short version, Jeremy. I watch the links and tell '
    'you what trips them, in plain English, with how confident I am '
    'and where my limits are. I can start or stop monitoring, tell '
    'you what’s connected, explain an alert, tune sensitivity and '
    'thresholds, turn settings on or off, and undo the last change. '
    'Talk to me like a person — “what just tripped?”, “that was a '
    'bird”, “quiet it down a little”. Say “help” for the full list. '
    'One line I don’t cross: Outride only listens. No jamming, no '
    'spoofing, no attacking anything.';

const String chatHelpText =
    'Here’s what I can do — all through the same controls as the app:\n'
    '• “start” / “stop” — start or stop monitoring (stop asks first).\n'
    '• “what’s connected?” — radios, links, and what the AI sees.\n'
    '• “explain that alert” / “what does likely noise mean?” — '
    'plain-English explanation with confidence and limits.\n'
    '• “turn the sensitivity down/up” — one small step; “way down” asks first.\n'
    '• “set the threshold to 9” / “set the Wi-Fi threshold to 8”.\n'
    '• “turn <setting> on/off” — alerts, Fetch voice, Wi-Fi vision, '
    'Remote ID, CoT, ZMeta, and the rest of Settings.\n'
    '• “turn off radio 2” / “disable the Silvus radio”.\n'
    '• “ignore node <name>” — hides it from my summaries only; the '
    'tripwire still watches it and still alerts.\n'
    '• “that’s not a drone” — saves a label for later training (the '
    'model never changes at runtime).\n'
    '• “show me only the Silvus tracks” / “show all”.\n'
    '• “elevation here” / “where is <place>” / “route to <place>” '
    '— ArcGIS (needs your API key in Settings; geocode is '
    'display-only, never stored).\n'
    '• “run code” — when nothing above covers it, the model can '
    'run short Dart code for it (full code execution, '
    'experimental).\n'
    '• “what did you change?” — what the autopilot tuned by itself.\n'
    '• “undo” — undoes the last change.\n'
    'I can’t jam, spoof, attack, or silence a detection that already '
    'fired — Outride only listens.';

/// Case-insensitive target resolution, shared by the parser and
/// the executor. Exact match first (case-insensitive), then a
/// unique substring / short-id match ("sim-a" finds "sim:SIM-A",
/// "90550" finds one "silvus:90550 → silvus:90551" link). Returns
/// the CANONICAL stored id — a validated lowercase Jev action
/// never stores 'sim-a' while status compares against raw 'SIM-A'.
/// Null when nothing matches, or when the substring match is
/// ambiguous (the caller then names the real targets).
String? chatResolveTarget(String target, Set<String> candidates) {
  final needle = target.toLowerCase();
  for (final c in candidates) {
    if (c.toLowerCase() == needle) return c;
  }
  final hits =
      candidates.where((c) => c.toLowerCase().contains(needle)).toList();
  if (hits.length == 1) return hits.single;
  return null;
}

class ChatIntentParser {
  const ChatIntentParser();

  ParsedChatInput parse(String raw, ChatParseContext ctx) {
    final input = normalize(raw);
    if (input.isEmpty) {
      return const ParsedUnknown('Say something first — try “help”.');
    }
    final refusal = chatGuardCheck(input);
    if (refusal != null) return ParsedRefusal(refusal);

    // Confirmations (only meaningful with a pending action; the
    // controller answers accordingly when there is none).
    final confirmation = tryConfirmation(input);
    if (confirmation != null) return confirmation;

    // A negated mutating command ("don't stop monitoring") is the
    // opposite of its positive form — refuse it plainly rather
    // than executing the positive command on a "yes" after a
    // misheard negation. The confirm step mitigates, but the parse
    // must not silently drop the "don't".
    if (_isNegatedMutating(input)) {
      return const ParsedUnknown(
        'That sounded like a “don’t” — I won’t change anything. '
        'If you do want a change, say it plainly, e.g. “stop monitoring”.',
      );
    }

    final arc = _tryArcGis(input);
    if (arc != null) return arc;
    JevAction? act;
    if (RegExp(r'^(set|turn|cut|enable|disable|activate|deactivate|'
            r'apagar|encender|activar|desactivar|allumer|eteindre)\b')
        .hasMatch(input)) {
      if ((act = _trySetting(input)) != null) return ParsedAction(act!);
    }
    if ((act = _tryConversational(input)) != null) {
      return ParsedAction(act!);
    }
    if ((act = _tryHelp(input)) != null) return ParsedAction(act!);
    if ((act = _tryCameraStatus(input)) != null) {
      return ParsedAction(act!);
    }
    if ((act = _tryExplain(input)) != null) return ParsedAction(act!);
    if ((act = _tryStatus(input)) != null) return ParsedAction(act!);
    if ((act = _tryAutopilotReport(input)) != null) {
      return ParsedAction(act!);
    }
    if ((act = _tryUndo(input)) != null) return ParsedAction(act!);
    if ((act = _tryStartStop(input)) != null) return ParsedAction(act!);
    if ((act = _tryCorrectLabel(input, ctx)) != null) {
      return ParsedAction(act!);
    }
    if ((act = _tryIgnore(input, ctx)) != null) return ParsedAction(act!);
    if ((act = _tryViewFilter(input)) != null) return ParsedAction(act!);
    if ((act = _trySetting(input)) != null) return ParsedAction(act!);
    if ((act = _tryRadio(input, ctx)) != null) return ParsedAction(act!);
    if ((act = _trySensitivity(input)) != null) {
      return ParsedAction(act!);
    }
    if ((act = _tryThreshold(input)) != null) return ParsedAction(act!);
    if ((act = _tryDetector(input)) != null) return ParsedAction(act!);
    if ((act = _tryGpsOrigin(input)) != null) return ParsedAction(act!);
    if ((act = _trySpeakTest(input)) != null) return ParsedAction(act!);
    return const ParsedUnknown(chatCapabilitiesText);
  }

  /// Normalize one input line for parsing and guard checks.
  /// Public so model producers can run the same guards and
  /// confirmation checks on the operator's words BEFORE the
  /// model is consulted — the model never decides a refusal or
  /// a confirm.
  static String normalize(String raw) {
    var s = raw.toLowerCase().trim();
    s = s.replaceAll('é', 'e').replaceAll('è', 'e')
        .replaceAll('í', 'i').replaceAll('á', 'a')
        .replaceAll('ü', 'u').replaceAll('ö', 'o');
    s = s.replaceAll(RegExp(r'[?!.,]+$'), '');
    s = s.replaceAll(RegExp(r'\s+'), ' ');
    return s;
  }

  /// A yes/no answer to a pending one-line confirm, or null when
  /// [input] (already normalized) is not a confirmation. Used by
  /// the parser and by model producers alike, so "yes" is never
  /// sent to a model.
  static ParsedConfirmation? tryConfirmation(String input) {
    if (_isYes(input)) return const ParsedConfirmation(true);
    if (_isNo(input)) return const ParsedConfirmation(false);
    return null;
  }

  static bool _isYes(String input) {
    // Explicit affirmatives only. Bare "ok" / "okay" / "sure" are
    // filler while a big confirm is pending — they must never
    // execute it.
    const yes = {
      'yes',
      'yeah',
      'yep',
      'confirm',
      'do it',
      'go ahead',
      'yes please',
      'confirmed', 'si', 'oui', 'ja', 'vale', 'dale',
    };
    return yes.contains(input);
  }

  static bool _isNo(String input) {
    const no = {
      'no',
      'nope',
      'cancel',
      'never mind',
      'nevermind',
      'don\'t',
      'do not', 'non', 'nein', 'cancelar', 'annuler',
    };
    return no.contains(input);
  }

  /// A "don't / do not / never" in front of a mutating verb.
  /// Checked after the exact yes/no answers, before intent
  /// parsing, so the negation is never silently dropped.
  static bool _isNegatedMutating(String input) {
    if (!RegExp(r"\b(don'?t|do not|never)\b").hasMatch(input)) {
      return false;
    }
    return RegExp(
      r'\b(stop|start|turn|disable|enable|mute|unmute|set|ignore|unignore|change|switch)\b',
    ).hasMatch(input);
  }

  static JevAction? _simple(String name) => JevAction.tryCreate(name, const {});

  /// Explicit ArcGIS phrases only. Place names keep the
  /// operator's words (normalized case is fine for geocoding).
  static ParsedArcGisQuery? _tryArcGis(String input) {
    // Gear/track questions are never place queries: "where is
    // the drone / radio 2 / node X" must not spend Esri quota.
    bool isGear(String place) =>
        // Places don't start with articles/possessives here:
        // "where is the sensitivity setting / my truck / that"
        // is not a geocode.
        RegExp(r'^(the|a|an|my|that|this|it|home)\b').hasMatch(place) ||
        RegExp(r'^(drone|radio|node|link|track|camera|defended|'
                r'fetch|silvus|meshtastic|target|contact|setting|'
                r'settings|button|screen)\b')
            .hasMatch(place);
    if (input == 'elevation here' ||
        input == "what's the elevation here" ||
        input == 'what is the elevation here' ||
        input == 'elevation at the defended point' ||
        input == 'elevation at defended point') {
      return const ParsedArcGisQuery('elevation', '');
    }
    for (final prefix in const [
      'geocode ',
      'where is ',
      'find place ',
    ]) {
      if (input.startsWith(prefix)) {
        final place = input.substring(prefix.length).trim();
        if (place.isNotEmpty && place.length <= 160 && !isGear(place)) {
          return ParsedArcGisQuery('geocode', place);
        }
      }
    }
    for (final prefix in const [
      'route to ',
      'driving route to ',
      'directions to ',
    ]) {
      if (input.startsWith(prefix)) {
        final place = input.substring(prefix.length).trim();
        if (place.isNotEmpty && place.length <= 160 && !isGear(place)) {
          return ParsedArcGisQuery('route', place);
        }
      }
    }
    return null;
  }

  static JevAction? _tryHelp(String input) {
    // Capability questions get the conversational capabilities
    // answer, NOT a status dump and not the full command list.
    // (Live bug Dec 11, 2026: "What can you do?" and "What are
    // your capabilities?" both fell through to status on the
    // model path — the producer now also pre-routes these here.)
    if (!hasCommandVerb(input) &&
        (input.contains('what can you do') ||
            input.contains('what are your capabilities') ||
            input.contains('your capabilities') ||
            input.contains('what do you do') ||
            input.contains('what are you able to do') ||
            input.contains('what are your skills') ||
            input.contains('your skills') ||
            input.contains('what skills') ||
            input.contains('what can i ask') ||
            input.contains('how do i use'))) {
      return JevAction.tryCreate(
          JevActions.explain, {'topic': 'capabilities'});
    }
    if (input == 'help' || input == 'commands') {
      return _simple(JevActions.help);
    }
    return null;
  }

  /// Deterministic small talk: greetings, thanks, identity.
  /// Answered here, never by the model, so they work the same
  /// with or without Qwen loaded — and so the model path can
  /// pre-route them instead of mapping "hey" onto some action.
  /// Public for the Qwen producer's pre-route.
  static JevAction? tryConversational(String input) =>
      _tryConversational(input);

  /// True when the line carries a command verb anywhere — small
  /// talk and capability pre-routes must never steal a command
  /// ("how are you doing, start monitoring" is a command).
  static bool hasCommandVerb(String input) => RegExp(
        r'\b(start|stop|turn|set|enable|disable|mute|unmute|ignore|'
        r'unignore|undo|show|hide|raise|lower|increase|decrease|'
        r'pause|resume|begin|switch|change|adjust)\b',
      ).hasMatch(input);

  /// Public negated-mutating check for model producers, so the
  /// pre-routes cannot swallow "don't stop monitoring, how are
  /// you" before the parser's negation handling sees it.
  static bool isNegatedMutating(String input) =>
      _isNegatedMutating(input);

  static JevAction? _tryConversational(String input) {
    if (hasCommandVerb(input)) return null;
    JevAction? chat(String reply) =>
        JevAction.tryCreate(JevActions.chat, {'reply': reply});
    const greetings = {
      'hi', 'hello', 'hey', 'hey there', 'hi there', 'hello there',
      'good morning', 'good afternoon', 'good evening', 'yo',
      'hey outride', 'hi outride', 'hello outride',
    };
    if (greetings.contains(input)) {
      return chat('Hey Jeremy. I’m here and listening. Ask me '
          'what’s going on, or tell me what you need.');
    }
    const thanks = {
      'thanks', 'thank you', 'thanks a lot', 'thank you very much',
      'appreciate it', 'good job', 'nice work', 'perfect',
    };
    if (thanks.contains(input)) {
      return chat('Anytime, Jeremy. That’s what I’m here for.');
    }
    if ((input == 'who are you' || input.startsWith('who are you ')) ||
        // Not "what are your capabilities" — that is the
        // capabilities question, handled by _tryHelp.
        input == 'what are you' ||
        input.startsWith('what are you ') &&
            !input.contains('capabilities') ||
        input == 'your name' ||
        input.contains("what's your name") ||
        input.contains('what is your name')) {
      return chat('I’m the assistant inside Outride — I watch the '
          'radio links with you and explain what crosses them. '
          'I run right here on this machine, and I only listen; '
          'I never transmit to disrupt anything.');
    }
    if (input == 'how are you' ||
        input.startsWith('how are you ') ||
        input == 'how is it going' ||
        input == 'how you doing' ||
        input.startsWith('how you doing ')) {
      // No state claim here — current picture comes from status.
      return chat('Running steady, Jeremy. Ask me what’s '
          'connected if you want the current picture.');
    }
    return null;
  }

  /// "Explain that alert / what does likely noise mean / can
  /// two nodes track it" — explanation questions, mapped to a
  /// topic the harness answers from live state + the training
  /// pack's honest limits. Runs before status: "what just
  /// tripped" is an explanation, not a device list.
  static JevAction? _tryExplain(String input) {
    // Commands are not questions: a mutating verb, correction,
    // undo, or status request ANYWHERE in the line wins over an
    // explanation ("please turn off remote id", "that track was
    // a bird", "undo that track change" are never explain).
    if (RegExp(
      r'\b(turn|set|disable|enable|mute|unmute|ignore|unignore|'
      r'start|stop|begin|pause|resume|undo|show|sensitive)\b',
    ).hasMatch(input)) {
      return null;
    }
    if (input.endsWith(' off') ||
        input.endsWith(' on') ||
        input.contains('that was') ||
        input.contains('was a ') ||
        input.contains('not a drone') ||
        input.startsWith('status')) {
      return null;
    }
    String? topic;
    if (input.contains('likely noise') ||
        input.contains('noise flag')) {
      topic = 'noise';
    } else if (input.contains('cooperative') ||
        input.contains('corroborated') ||
        input.contains('remote id') ||
        input.contains('ads-b') ||
        input.contains('adsb')) {
      topic = 'cooperative';
    } else if (input.contains('what did the camera see') ||
        input.contains('what does the camera see') ||
        input.contains('vision event') ||
        input.contains('what moved')) {
      topic = 'vision';
    } else if (input.contains('two nodes') ||
        input.contains('triangulate') ||
        input.contains('fiber') ||
        input.contains('can it see') ||
        input.contains("what can't it") ||
        input.contains('limits')) {
      topic = 'limits';
    } else if (input.contains('no devices') ||
        input.contains('nothing showing') ||
        input.contains('not showing up') ||
        input.contains('no radios') ||
        input.contains('why is nothing')) {
      topic = 'troubleshoot';
    } else if (input.contains('explain') ||
        input.contains('what just tripped') ||
        input.contains('what tripped') ||
        input.contains('explain the alert') ||
        input.contains('explain that') ||
        input.contains('what was that alert') ||
        input.contains('how confident') ||
        input.contains('what is that track') ||
        input.contains('that track')) {
      topic = 'alert';
    }
    if (topic == null) return null;
    return JevAction.tryCreate(
        JevActions.explain, {'topic': topic});
  }

  /// "What camera is this" — the camera question. Answered from
  /// the snapshot's camera list (rule-based, no model needed):
  /// identity, capabilities, what it sees, and its settings as
  /// the app knows them. Runs BEFORE [_tryStatus]: "what can the
  /// camera do" is about the camera, not the view.
  static JevAction? _tryCameraStatus(String input) {
    if (input.contains('what camera is this') ||
        input.contains('which camera is this') ||
        input.contains('what cameras are connected') ||
        input.contains('what cameras do we have') ||
        input.contains('what cameras are there') ||
        input.contains('list cameras') ||
        input.contains('show cameras') ||
        input.contains('what camera') ||
        input.contains('which camera') ||
        input.contains('camera settings') ||
        input.contains('what settings does the camera have') ||
        input.contains('camera capabilities') ||
        input.contains('what can the camera do') ||
        input.contains('what does the camera do') ||
        input.contains('tell me about the camera') ||
        input.contains('describe the camera')) {
      return _simple(JevActions.cameraStatus);
    }
    return null;
  }

  static JevAction? _tryStatus(String input) {
    if (input.contains('what\'s connected') ||
        input.contains('whats connected') ||
        input.contains('what is connected') ||
        input.contains('what integrations') ||
        input.contains('list integrations') ||
        input.contains('show integrations') ||
        input.contains('what radios') ||
        input.contains('how many links') ||
        input.contains('what do you see') ||
        input.contains('anything moving') ||
        input.contains('what\'s happening') ||
        input.contains('whats happening') ||
        input.contains('latest event') ||
        input.contains('what was that') ||
        input == 'status' ||
        input.contains('status')) {
      return _simple(JevActions.status);
    }
    return null;
  }

  static JevAction? _tryAutopilotReport(String input) {
    if (input.contains('what did you change') ||
        input.contains('what have you changed') ||
        input.contains('what did the autopilot') ||
        input.contains('what has the autopilot') ||
        input.contains('what did you do')) {
      return _simple(JevActions.autopilotReport);
    }
    return null;
  }

  static JevAction? _tryUndo(String input) {
    if (input == 'undo' ||
        input == 'undo that' ||
        input.contains('undo the last') ||
        input.contains('undo that change')) {
      return _simple(JevActions.undo);
    }
    return null;
  }

  static JevAction? _tryStartStop(String input) {
    if (input == 'start' ||
        input.contains('start monitoring') ||
        input.contains('begin monitoring') ||
        input.contains('start watching')) {
      return _simple(JevActions.startMonitoring);
    }
    if (input == 'stop' ||
        input.contains('stop monitoring') ||
        input.contains('pause monitoring') ||
        input.contains('stop watching')) {
      return _simple(JevActions.stopMonitoring);
    }
    return null;
  }

  /// Correction vocabulary. "not a drone" / false alarm / a named
  /// thing the crossing was. Anything in "that was X" form with an
  /// unrecognized X is kept verbatim as the correction (≤120 chars
  /// by Jev validation) — the label is the operator's words.
  static const _correctionWords = {
    'not a drone': 'not_drone',
    'not drone': 'not_drone',
    'false alarm': 'false_alarm',
    'interference': 'interference',
    'passing': 'passing',
    'lingering': 'lingering',
    'a person': 'person',
    'person': 'person',
    'a car': 'vehicle',
    'car': 'vehicle',
    'vehicle': 'vehicle',
    'a bird': 'bird',
    'bird': 'bird',
    'an animal': 'animal',
    'animal': 'animal',
  };

  static JevAction? _tryCorrectLabel(String input, ChatParseContext ctx) {
    if (!ctx.hasEvents) return null;
    String? correction;
    for (final e in _correctionWords.entries) {
      if (input.contains(e.key)) {
        correction = e.value;
        break;
      }
    }
    correction ??= () {
      final m = RegExp(r"^(that was|that'?s|it was) (.+)$").firstMatch(input);
      if (m == null) return null;
      final rest = m.group(2)!.trim();
      if (rest.isEmpty || rest.length > 100) return null;
      if (rest.contains('drone') && !rest.startsWith('not')) return null;
      return rest;
    }();
    if (correction == null) return null;
    return JevAction.tryCreate(JevActions.correctLabel, {
      'correction': correction,
      'event': 'latest',
    });
  }

  static JevAction? _tryIgnore(String input, ChatParseContext ctx) {
    final unignore = input.startsWith('stop ignoring') ||
        input.startsWith('unignore') ||
        input.contains('stop ignoring');
    // Explicit "ignore/unignore node|link <id>": the id runs to
    // the end of the line, so real link keys ("silvus:90550 →
    // silvus:90551", spaces + U+2192) and Meshtastic ids
    // ("meshtastic:!a1b2c3d4") resolve — the old [a-z0-9_.:>\-]+
    // token class could capture neither.
    final m = RegExp(
      r'(ignore|mute|unignore|stop ignoring)( the)? (node|link) (.+)$',
    ).firstMatch(input);
    if (m != null) {
      final kind = m.group(3)!;
      final target = m.group(4)!.trim();
      final resolved = chatResolveTarget(
        target,
        kind == 'node' ? ctx.nodeIds : ctx.linkKeys,
      );
      if (resolved == null) return null; // controller names the real targets
      final name = unignore
          ? (kind == 'node'
              ? JevActions.unignoreNode
              : JevActions.unignoreLink)
          : (kind == 'node'
              ? JevActions.ignoreNode
              : JevActions.ignoreLink);
      return JevAction.tryCreate(name, {kind: resolved});
    }
    // Bare "ignore <id>" / "unignore <id>": resolve against known
    // nodes, then links (case-insensitive, unique substring ok).
    final bare = RegExp(r'^(ignore|unignore|stop ignoring) (.+)$')
        .firstMatch(input);
    if (bare != null) {
      final target = bare.group(2)!.trim();
      final bareUnignore = bare.group(1)! != 'ignore';
      final node = chatResolveTarget(target, ctx.nodeIds);
      if (node != null) {
        return JevAction.tryCreate(
          bareUnignore ? JevActions.unignoreNode : JevActions.ignoreNode,
          {'node': node},
        );
      }
      final link = chatResolveTarget(target, ctx.linkKeys);
      if (link != null) {
        return JevAction.tryCreate(
          bareUnignore ? JevActions.unignoreLink : JevActions.ignoreLink,
          {'link': link},
        );
      }
    }
    return null;
  }

  static const _filterWords = {
    'silvus': 'silvus',
    'wifi': 'wifi',
    'wi-fi': 'wifi',
    'meshtastic': 'meshtastic',
    'mesh': 'meshtastic',
    'fetch': 'fetch',
    'ble': 'ble',
    'bluetooth': 'ble',
    'sdr': 'sdr',
  };

  static JevAction? _tryViewFilter(String input) {
    if (input == 'show all' ||
        input.contains('show all') ||
        input.contains('show everything')) {
      return JevAction.tryCreate(JevActions.setViewFilter, {
        'filter': 'all',
      });
    }
    final m = RegExp(r'show( me)? only( the)? ([a-z-]+)').firstMatch(input);
    if (m != null) {
      final filter = _filterWords[m.group(3)!];
      if (filter != null) {
        return JevAction.tryCreate(JevActions.setViewFilter, {
          'filter': filter,
        });
      }
    }
    return null;
  }

  static JevAction? _tryRadio(String input, ChatParseContext ctx) {
    final off = input.contains('turn off') ||
        input.contains('disable') ||
        input.contains('disconnect');
    final on = input.contains('turn on') ||
        input.contains('enable') ||
        input.contains('reconnect');
    if (!off && !on) return null;
    // A voice/notification phrase is a setting, never a radio:
    // "turn fetch voice off" must not disable the Fetch ball
    // radio, and "turn fetch notifications off" must not either.
    // (_trySetting runs before this, so this is defense in depth.)
    if (input.contains('voice') || input.contains('notification')) {
      return null;
    }
    if (!input.contains('radio') &&
        !input.contains('silvus') &&
        !input.contains('meshtastic') &&
        !input.contains('fetch')) {
      return null;
    }
    String? ref;
    final numbered = RegExp(r'radio (\d+)').firstMatch(input);
    if (numbered != null) {
      ref = 'radio ${numbered.group(1)}';
      // Numbered refs validate against known radios; an unknown
      // number falls through to the unknown-target hint.
      if (!ctx.radioRefs.contains(ref)) return null;
    } else {
      for (final candidate in ctx.radioRefs) {
        if (candidate.isNotEmpty && input.contains(candidate)) {
          ref = candidate;
          break;
        }
      }
    }
    ref ??= () {
      if (input.contains('silvus')) return 'silvus';
      if (input.contains('meshtastic')) return 'meshtastic';
      if (input.contains('fetch')) return 'fetch';
      return null;
    }();
    if (ref == null) return null;
    return JevAction.tryCreate(JevActions.setRadioEnabled, {
      'radio': ref,
      'enabled': on,
    });
  }

  static JevAction? _trySensitivity(String input) {
    if (!input.contains('sensitivity') && !input.contains('sensitive')) {
      return null;
    }
    final down = input.contains('down') || input.contains('less');
    final up = input.contains('up') || input.contains('more');
    if (!down && !up) return null;
    final steps = (input.contains('way') || input.contains('a lot')) ? 3 : 1;
    return JevAction.tryCreate(JevActions.sensitivityStep, {
      'direction': down ? 'down' : 'up',
      'steps': steps,
    });
  }

  static double? _numberAfter(String input, String marker) {
    final i = input.indexOf(marker);
    if (i < 0) return null;
    final rest = input.substring(i + marker.length);
    final m = RegExp(r'(-?\d+(?:\.\d+)?)').firstMatch(rest);
    return m == null ? null : double.tryParse(m.group(1)!);
  }

  static JevAction? _tryThreshold(String input) {
    if (!input.contains('threshold') && !input.contains('sensitivity to')) {
      return null;
    }
    final wifi = input.contains('wifi') || input.contains('wi-fi');
    final value = _numberAfter(input, 'to');
    if (value == null) return null;
    if (wifi) {
      return JevAction.tryCreate(JevActions.setThreshold, {
        'wifi_db': value,
      });
    }
    return JevAction.tryCreate(JevActions.setThreshold, {'dip_db': value});
  }

  static JevAction? _tryDetector(String input) {
    final pollEvery =
        RegExp(r'poll every (\d+(?:\.\d+)?) seconds?').firstMatch(input);
    if (pollEvery != null) {
      final v = double.tryParse(pollEvery.group(1)!);
      if (v == null) return null;
      return JevAction.tryCreate(JevActions.setDetector, {
        'field': 'poll_interval',
        'value': v,
      });
    }
    if (input.contains('confirm polls')) {
      final v = _numberAfter(input, 'to');
      if (v == null) return null;
      return JevAction.tryCreate(JevActions.setDetector, {
        'field': 'confirm_polls',
        'value': v.toInt(),
      });
    }
    if (input.contains('baseline window')) {
      final v = _numberAfter(input, 'to');
      if (v == null) return null;
      return JevAction.tryCreate(JevActions.setDetector, {
        'field': 'baseline_window',
        'value': v.toInt(),
      });
    }
    if (input.contains('poll interval')) {
      final v = _numberAfter(input, 'to');
      if (v == null) return null;
      return JevAction.tryCreate(JevActions.setDetector, {
        'field': 'poll_interval',
        'value': v,
      });
    }
    return null;
  }

  /// Spoken setting names, longest first so "fetch voice rate"
  /// wins over "fetch voice". Each maps onto a [chatSettingSpecs]
  /// key; the value comes from on/off or "set … to <number>".
  static const _settingPhrases = {
    'fetch voice rate': 'fetch_voice_rate',
    'voice rate': 'fetch_voice_rate',
    'voice speed': 'fetch_voice_rate',
    'air type threshold': 'cot_air_type_threshold',
    'coincidence radius': 'cot_coincidence_radius_m',
    'publish floor': 'cot_publish_floor',
    'fetch notifications': 'fetch_notifications_enabled',
    'trip notifications': 'fetch_notifications_enabled',
    'fetch voice mute': 'fetch_voice_muted',
    'mute fetch voice': 'fetch_voice_muted',
    'fetch voice': 'fetch_voice_enabled',
    'voice alerts': 'alerts_enabled',
    'alerts': 'alerts_enabled',
    'alert': 'alerts_enabled',
    'wifi vision': 'wifi_vision',
    'wifi sensing': 'wifi_vision',
    'wifi sensor': 'wifi_vision',
    'auto connect': 'auto_connect_silvus_usb',
    'auto-connect': 'auto_connect_silvus_usb',
    'remote id': 'remote_id_enabled',
    'cot listen': 'cot_listen_enabled',
    'cot emit': 'cot_emit_enabled',
    'cot export': 'cot_emit_enabled',
    'cot multicast': 'cot_emit_use_multicast',
    'zmeta': 'zmeta_enabled',
    'cloudflare auto': 'cloudflare_auto',
    'tile one to one': 'tile_one_to_one',
    'tile 1:1': 'tile_one_to_one',
    'one to one': 'tile_one_to_one',
    'gps follow': 'live_gps_follow',
    'phone tier': 'phone_tier_enabled',
    'device signatures': 'device_signatures_enabled',
  };

  static double? _numberWord(String input) {
    const words = {
      'zero': 0, 'one': 1, 'two': 2, 'three': 3, 'four': 4,
      'five': 5, 'six': 6, 'seven': 7, 'eight': 8, 'nine': 9,
      'ten': 10, 'eleven': 11, 'twelve': 12, 'fifteen': 15,
      'twenty': 20, 'thirty': 30, 'forty': 40, 'sixty': 60,
      'uno': 1, 'dos': 2, 'tres': 3, 'cuatro': 4, 'cinco': 5,
      'diez': 10, 'un': 1, 'deux': 2, 'trois': 3, 'cinq': 5,
      'dix': 10, 'eins': 1, 'zwei': 2, 'drei': 3, 'funf': 5,
      'zehn': 10,
    };
    // Compound: "twenty five" = 25 (position-aware).
    final compound = RegExp(
            r'\b(twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)[ -]'
            r'(one|two|three|four|five|six|seven|eight|nine)\b')
        .firstMatch(input);
    if (compound != null) {
      return (words[compound.group(1)]! + words[compound.group(2)]!)
          .toDouble();
    }
    for (final e in words.entries) {
      if (RegExp('\\b${e.key}\\b').hasMatch(input)) {
        return e.value.toDouble();
      }
    }
    return null;
  }

  static JevAction? _trySetting(String input) {
    String? key;
    // Longest registry label wins over short phrases
    // ("zmeta host" the string, not "zmeta" the toggle).
    final labels = chatSettingSpecs.entries.toList()
      ..sort((a, b) => b.value.label.length.compareTo(a.value.label.length));
    const detectorKeys = {
      'confirm_polls', 'baseline_window', 'poll_interval',
      'dip_threshold', 'wifi_dip_threshold_db',
    };
    for (final e in labels) {
      if (!detectorKeys.contains(e.key) &&
          e.value.label.length >= 8 &&
          input.contains(e.value.label)) {
        key = e.key;
        break;
      }
    }
    if (key == null) {
      for (final e in _settingPhrases.entries) {
        if (input.contains(e.key)) {
          key = e.value;
          break;
        }
      }
    }
    if (key == null) {
      // Full-registry phrases: every spec label is speakable
      // (longest label first so specific wins over generic).
      final labels = chatSettingSpecs.entries.toList()
        ..sort((a, b) => b.value.label.length.compareTo(a.value.label.length));
      for (final e in labels) {
        if (!detectorKeys.contains(e.key) &&
            input.contains(e.value.label)) {
          key = e.key;
          break;
        }
      }
    }
    if (key == null) return null;
    final spec = chatSettingSpecs[key]!;
    if (spec.type == 'bool') {
      // Word-boundaried: "on" inside "drone" is not an on-switch.
      bool hasWord(String w) =>
          RegExp('\\b$w\\b').hasMatch(input);
      final off = hasWord('off') ||
          hasWord('disable') ||
          hasWord('deactivate') ||
          input.contains('cut off') ||
          input.contains('shut off') ||
          hasWord('apagar') ||
          hasWord('desactivar') ||
          hasWord('eteindre') ||
          hasWord('aus');
      final on = hasWord('on') ||
          hasWord('enable') ||
          hasWord('activate') ||
          input.contains('cut on') ||
          input.contains('fire up') ||
          hasWord('encender') ||
          hasWord('activar') ||
          hasWord('allumer') ||
          hasWord('ein');
      final muteWord = hasWord('mute');
      final unmuteWord = hasWord('unmute');
      final Object value;
      if (key == 'fetch_voice_muted') {
        // true = muted: the opposite polarity of "voice on/off".
        // "mute fetch voice" mutes, "unmute" unmutes, "turn fetch
        // voice mute off" unmutes, "... mute on" mutes.
        if (unmuteWord) {
          value = false;
        } else if (muteWord) {
          value = !off;
        } else if (off || on) {
          value = on && !off;
        } else {
          return null;
        }
      } else {
        if (!off && !on && !muteWord) return null;
        // "mute fetch voice" is an off; "unmute" is an on.
        value = unmuteWord ? true : !(off || muteWord);
      }
      return JevAction.tryCreate(JevActions.setSetting, {
        'setting': key,
        'value': value,
      });
    }
    if (spec.type == 'string') {
      final i = input.lastIndexOf(' to ');
      if (i < 0) return null;
      final value = input.substring(i + 4).trim();
      if (value.isEmpty) return null;
      return JevAction.tryCreate(JevActions.setSetting, {
        'setting': key,
        'value': value,
      });
    }
    final v = _numberAfter(input, 'to') ?? _numberWord(input);
    if (v == null) return null;
    final value = spec.type == 'int' ? v.toInt() : v;
    return JevAction.tryCreate(JevActions.setSetting, {
      'setting': key,
      'value': value,
    });
  }

  static JevAction? _tryGpsOrigin(String input) {
    if (input.contains('set gps origin here') ||
        input.contains('mark gps origin here') ||
        input.contains('set origin here')) {
      return _simple(JevActions.setGpsOriginHere);
    }
    return null;
  }

  static JevAction? _trySpeakTest(String input) {
    if (input.contains('test voice') ||
        input.contains('test the voice') ||
        input.contains('speak a test') ||
        input.contains('speak test')) {
      return _simple(JevActions.speakTest);
    }
    return null;
  }
}

// ------------------------------------------------------------------
// Producers — the seam the harness swaps across.
//
// A producer turns one operator line into one [ParsedChatInput].
// The controller only ever sees this interface, so replacing the
// brain behind the chat is a one-line change at the page: pass a
// different producer to [ChatHarnessController]. The executor,
// the guards, and the UI never change — whichever producer runs,
// the executor still validates EVERY field of the [JevAction]
// before executing anything.
//
// [RuleBasedChatProducer] is the deterministic parser built with
// the harness: always available, always the fallback. Model
// producers (see chat_qwen_producer.dart) degrade to it whenever
// the model is absent, failed, slow, or answers malformed JSON.
// ------------------------------------------------------------------

/// One brain behind the chat: operator words in, one parsed
/// result out. [snapshot] is the small Outride snapshot the
/// producer may show the model — rule-based producers ignore it.
abstract class ChatIntentProducer {
  /// [skillPrompt] is the routed skill's framed playbook block
  /// (chat_skills.dart) for this turn, or null when no skill
  /// routed. Model producers inject it; rule-based producers
  /// ignore it. It never widens the action set — the controller
  /// gates the produced action against the skill's manifest.
  Future<ParsedChatInput> produce(
    String raw,
    ChatParseContext ctx,
    ChatModelSnapshot snapshot, {
    List<ChatMessage> history = const [],
    String? skillPrompt,
  });

  /// Honest one-line description for the greeting / status line,
  /// e.g. whether a model is actually running behind this
  /// producer. Never claims a model is running when it isn't.
  String get description;
}

/// The deterministic rule-based parser, as a producer. Always
/// available; the fallback every other producer degrades to.
class RuleBasedChatProducer implements ChatIntentProducer {
  const RuleBasedChatProducer({this.parser = const ChatIntentParser()});

  final ChatIntentParser parser;

  @override
  Future<ParsedChatInput> produce(
    String raw,
    ChatParseContext ctx,
    ChatModelSnapshot snapshot, {
    List<ChatMessage> history = const [],
    String? skillPrompt,
  }) async =>
      parser.parse(raw, ctx);

  @override
  String get description =>
      'Built-in commands — no language model loaded.';
}

// ------------------------------------------------------------------
// Commands: one validated Jev action = one undoable command. The
// executor builds commands ONLY from validated [JevAction] values
// (never from raw text or raw JSON), and each command applies
// through the action surface and reverts through the same setters.
// ------------------------------------------------------------------

/// A mutating action with its inverse.
abstract class ChatCommand {
  String get description;
  String get undoDescription;

  /// Set by [apply]: false when nothing changed — already in the
  /// target state, or the write failed. The executor reports the
  /// reply either way but only pushes changed commands onto the
  /// undo stack, so undoing a no-op can never create a change.
  bool changed = true;

  /// Apply the change. Returns the one-line reply.
  Future<String> apply();

  /// Undo it. Returns the one-line reply.
  Future<String> revert();
}

class _ChatBuildResult {
  const _ChatBuildResult(this.command, this.reason);
  final ChatCommand? command;

  /// Plain reason when no command could be built (unknown target,
  /// no event to correct). Never a guessed action.
  final String? reason;
}

/// Mutable harness-owned state commands read/write: the ignored
/// set (persisted) and the view filter (session-only).
class ChatHarnessMutableState {
  ChatIgnoredSet ignored = const ChatIgnoredSet();
  String viewFilter = 'all';
}

String _fmtDb(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

class _StartCommand extends ChatCommand {
  _StartCommand(this._surface) : _wasPolling = _surface.polling;
  final ChatActionSurface _surface;

  // Captured eagerly — see _SensitivityStepCommand. Monitoring was
  // already running, so apply() is a no-op and undo() never
  // restarts a session that was never stopped (start() clears
  // history/events/triage).
  final bool _wasPolling;

  @override
  String get description => 'Start monitoring';
  @override
  String get undoDescription => 'Stop monitoring';

  @override
  Future<String> apply() async {
    if (_wasPolling) {
      changed = false;
      return 'Monitoring is already running — nothing changed.';
    }
    _surface.start();
    return 'Monitoring started.';
  }

  @override
  Future<String> revert() async {
    if (_wasPolling) {
      return 'Nothing to undo — monitoring was already running.';
    }
    _surface.stop();
    return 'Undone — monitoring stopped.';
  }
}

class _StopCommand extends ChatCommand {
  _StopCommand(this._surface) : _wasPolling = _surface.polling;
  final ChatActionSurface _surface;

  // Captured eagerly — undoing a stop that never stopped anything
  // must not START monitoring.
  final bool _wasPolling;

  @override
  String get description => 'Stop monitoring';
  @override
  String get undoDescription => 'Start monitoring';

  @override
  Future<String> apply() async {
    if (!_wasPolling) {
      changed = false;
      return 'Monitoring is already stopped — nothing changed.';
    }
    _surface.stop();
    return 'Monitoring stopped.';
  }

  @override
  Future<String> revert() async {
    if (!_wasPolling) {
      return 'Nothing to undo — monitoring was already stopped.';
    }
    _surface.start();
    return 'Undone — monitoring started.';
  }
}

class _SensitivityStepCommand extends ChatCommand {
  _SensitivityStepCommand(this._surface, this._down, this._steps)
      : _oldDip = _surface.dipThreshold,
        _oldWifi = _surface.wifiDipThresholdDb,
        _newDip = (_surface.dipThreshold + (_down ? -0.5 : 0.5) * _steps)
            .clamp(3.0, 12.0),
        _newWifi = (_surface.wifiDipThresholdDb + (_down ? -0.5 : 0.5) * _steps)
            .clamp(3.0, 12.0);
  final ChatActionSurface _surface;
  final bool _down;
  final int _steps;

  // Old values are captured EAGERLY in the initializer list — a
  // `late final` read at revert time would see the NEW values.
  final double _oldDip;
  final double _oldWifi;
  final double _newDip;
  final double _newWifi;

  @override
  String get description =>
      'Sensitivity ${_down ? 'down' : 'up'} $_steps step${_steps > 1 ? 's' : ''}';
  @override
  String get undoDescription => 'Restore sensitivity';

  @override
  Future<String> apply() async {
    if (_newDip == _oldDip && _newWifi == _oldWifi) {
      changed = false;
      return 'Sensitivity is already at the '
          '${_down ? 'lowest' : 'highest'} — RF threshold '
          '${_fmtDb(_oldDip)} dB, Wi-Fi threshold ${_fmtDb(_oldWifi)} dB. '
          'Nothing changed.';
    }
    await _surface.setDipThreshold(_newDip);
    await _surface.setWifiDipThresholdDb(_newWifi);
    return 'Sensitivity ${_down ? 'down' : 'up'} — RF threshold '
        '${_fmtDb(_newDip)} dB, Wi-Fi threshold ${_fmtDb(_newWifi)} dB.';
  }

  @override
  Future<String> revert() async {
    await _surface.setDipThreshold(_oldDip);
    await _surface.setWifiDipThresholdDb(_oldWifi);
    return 'Undone — thresholds back to RF ${_fmtDb(_oldDip)} dB, '
        'Wi-Fi ${_fmtDb(_oldWifi)} dB.';
  }
}

class _SetThresholdCommand extends ChatCommand {
  _SetThresholdCommand(this._surface, this._dip, this._wifi)
      : _oldDip = _surface.dipThreshold,
        _oldWifi = _surface.wifiDipThresholdDb;
  final ChatActionSurface _surface;
  final double? _dip;
  final double? _wifi;

  // Captured eagerly — see _SensitivityStepCommand.
  final double _oldDip;
  final double _oldWifi;

  @override
  String get description => 'Set thresholds';
  @override
  String get undoDescription => 'Restore thresholds';

  @override
  Future<String> apply() async {
    final dipChanged = _dip != null && _dip != _oldDip;
    final wifiChanged = _wifi != null && _wifi != _oldWifi;
    if (!dipChanged && !wifiChanged) {
      changed = false;
      final parts = <String>[
        if (_dip != null) 'RF ${_fmtDb(_dip)} dB',
        if (_wifi != null) 'Wi-Fi ${_fmtDb(_wifi)} dB',
      ];
      return 'Thresholds are already at ${parts.join(', ')}. '
          'Nothing changed.';
    }
    if (dipChanged) await _surface.setDipThreshold(_dip);
    if (wifiChanged) await _surface.setWifiDipThresholdDb(_wifi);
    final parts = <String>[
      if (_dip != null) 'RF ${_fmtDb(_dip)} dB',
      if (_wifi != null) 'Wi-Fi ${_fmtDb(_wifi)} dB',
    ];
    return 'Thresholds set — ${parts.join(', ')}.';
  }

  @override
  Future<String> revert() async {
    await _surface.setDipThreshold(_oldDip);
    await _surface.setWifiDipThresholdDb(_oldWifi);
    return 'Undone — thresholds back to RF ${_fmtDb(_oldDip)} dB, '
        'Wi-Fi ${_fmtDb(_oldWifi)} dB.';
  }
}

class _SetDetectorCommand extends ChatCommand {
  _SetDetectorCommand(this._surface, this._field, this._value)
      : _old = _readOld(_surface, _field);
  final ChatActionSurface _surface;
  final String _field;
  final num _value;

  // Captured eagerly — see _SensitivityStepCommand.
  final Object? _old;

  static Object? _readOld(ChatActionSurface surface, String field) =>
      switch (field) {
        'confirm_polls' => surface.confirmPolls,
        'baseline_window' => surface.baselineWindow,
        'poll_interval' => surface.pollInterval,
        _ => null,
      };

  String get _label => switch (_field) {
        'confirm_polls' => 'confirm polls',
        'baseline_window' => 'baseline window',
        'poll_interval' => 'poll interval',
        _ => _field,
      };

  @override
  String get description => 'Set $_label to $_value';
  @override
  String get undoDescription => 'Restore $_label';

  @override
  Future<String> apply() async {
    if (_value == _old) {
      changed = false;
      return '${_label[0].toUpperCase()}${_label.substring(1)} is '
          'already $_value. Nothing changed.';
    }
    switch (_field) {
      case 'confirm_polls':
        await _surface.setConfirmPolls(_value.toInt());
      case 'baseline_window':
        await _surface.setBaselineWindow(_value.toInt());
      case 'poll_interval':
        await _surface.setPollInterval(_value.toDouble());
    }
    // Confirm polls / baseline window / poll interval only change
    // what the NEXT monitoring session builds: the live tripwire
    // is a snapshot built at start, and the poll timers capture
    // the interval at start. Say so — the reply must not claim
    // the running detector changed.
    return '${_label[0].toUpperCase()}${_label.substring(1)} set to '
        '$_value. Takes effect when monitoring restarts.';
  }

  @override
  Future<String> revert() async {
    final old = _old;
    if (old == null) return 'Nothing to restore.';
    switch (_field) {
      case 'confirm_polls':
        await _surface.setConfirmPolls(old as int);
      case 'baseline_window':
        await _surface.setBaselineWindow(old as int);
      case 'poll_interval':
        await _surface.setPollInterval(old as double);
    }
    return 'Undone — $_label back to $old.';
  }
}

class _SetSettingCommand extends ChatCommand {
  _SetSettingCommand(this._surface, this._key, this._value)
      : _old = _surface.readSetting(_key);
  final ChatActionSurface _surface;
  final String _key;
  final Object _value;

  // Captured eagerly — see _SensitivityStepCommand.
  final Object? _old;
  String get _label => chatSettingSpecs[_key]!.label;

  String _render(Object? v) => v is bool ? (v ? 'on' : 'off') : '$v';

  @override
  String get description => 'Set $_label to ${_render(_value)}';
  @override
  String get undoDescription => 'Restore $_label';

  @override
  Future<String> apply() async {
    if (_value == _old) {
      changed = false;
      return '$_label is already ${_render(_value)}. Nothing changed.';
    }
    await _surface.applySetting(_key, _value);
    var extra = '';
    if (_key == 'alerts_enabled' && _value == false) {
      extra = ' The tripwire still detects — only the voice and '
          'haptic alerts are off.';
    }
    return '$_label ${_render(_value)}.$extra';
  }

  @override
  Future<String> revert() async {
    final old = _old;
    if (old == null) return 'Nothing to restore.';
    await _surface.applySetting(_key, old);
    return 'Undone — $_label back to ${_render(old)}.';
  }
}

class _SetRadioCommand extends ChatCommand {
  _SetRadioCommand(
    this._surface,
    this._index,
    this._enabled,
    this._label,
    this._wasEnabled,
  );
  final ChatActionSurface _surface;
  final int _index;
  final bool _enabled;
  final String _label;

  // Captured eagerly at build time — undo restores the prior
  // state instead of flipping (a radio already off must stay off
  // after "turn off radio 2" → undo).
  final bool _wasEnabled;

  @override
  String get description => '${_enabled ? 'Enable' : 'Disable'} radio $_label';
  @override
  String get undoDescription =>
      '${_enabled ? 'Disable' : 'Enable'} radio $_label';

  @override
  Future<String> apply() async {
    if (_enabled == _wasEnabled) {
      changed = false;
      return 'Radio $_label is already '
          '${_enabled ? 'enabled' : 'disabled'} — nothing changed.';
    }
    await _surface.setRadioEnabled(_index, _enabled);
    return 'Radio $_label ${_enabled ? 'enabled' : 'disabled'}.';
  }

  @override
  Future<String> revert() async {
    await _surface.setRadioEnabled(_index, _wasEnabled);
    return 'Undone — radio $_label '
        '${_wasEnabled ? 'enabled' : 'disabled'}.';
  }
}

class _IgnoreCommand extends ChatCommand {
  _IgnoreCommand(this._state, this._store, this._node, this._target)
      : _wasIgnored = _node
            ? _state.ignored.nodes.contains(_target)
            : _state.ignored.links.contains(_target);
  final ChatHarnessMutableState _state;
  final ChatHarnessStore _store;

  /// true = node, false = link.
  final bool _node;
  final String _target;

  // Captured eagerly at build time — undo restores the prior
  // membership instead of removing unconditionally (ignoring an
  // already-ignored node, then undo, must leave it ignored).
  final bool _wasIgnored;

  @override
  String get description => 'Ignore $_target';
  @override
  String get undoDescription => 'Stop ignoring $_target';

  @override
  Future<String> apply() async {
    if (_wasIgnored) {
      changed = false;
      return 'Already ignoring $_target in my summaries — '
          'nothing changed.';
    }
    _state.ignored = _node
        ? _state.ignored.copyWith(
            nodes: {..._state.ignored.nodes, _target},
          )
        : _state.ignored.copyWith(
            links: {..._state.ignored.links, _target},
          );
    if (!await _store.saveIgnored(_state.ignored)) {
      _setIgnored(_target, _wasIgnored);
      changed = false;
      return 'Couldn’t save that — the ignored list didn’t persist. '
          'Nothing changed.';
    }
    return 'Ignoring $_target in my summaries. The tripwire still '
        'watches it — I can’t silence alerts.';
  }

  @override
  Future<String> revert() async {
    _setIgnored(_target, _wasIgnored);
    await _store.saveIgnored(_state.ignored);
    return _wasIgnored
        ? 'Undone — still ignoring $_target.'
        : 'Undone — $_target is back in my summaries.';
  }

  void _setIgnored(String target, bool ignored) {
    _state.ignored = _node
        ? _state.ignored.copyWith(
            nodes: ignored
                ? {..._state.ignored.nodes, target}
                : _state.ignored.nodes
                    .where((n) => n != target)
                    .toSet(),
          )
        : _state.ignored.copyWith(
            links: ignored
                ? {..._state.ignored.links, target}
                : _state.ignored.links
                    .where((l) => l != target)
                    .toSet(),
          );
  }
}

class _UnignoreCommand extends ChatCommand {
  _UnignoreCommand(this._state, this._store, this._node, this._target)
      : _wasIgnored = _node
            ? _state.ignored.nodes.contains(_target)
            : _state.ignored.links.contains(_target);
  final ChatHarnessMutableState _state;
  final ChatHarnessStore _store;
  final bool _node;
  final String _target;

  // Captured eagerly at build time — see _IgnoreCommand.
  final bool _wasIgnored;

  @override
  String get description => 'Stop ignoring $_target';
  @override
  String get undoDescription => 'Ignore $_target again';

  @override
  Future<String> apply() async {
    if (!_wasIgnored) {
      changed = false;
      return '$_target isn’t ignored — nothing changed.';
    }
    _state.ignored = _node
        ? _state.ignored.copyWith(
            nodes: _state.ignored.nodes.where((n) => n != _target).toSet(),
          )
        : _state.ignored.copyWith(
            links: _state.ignored.links.where((l) => l != _target).toSet(),
          );
    if (!await _store.saveIgnored(_state.ignored)) {
      _setIgnored(_target, _wasIgnored);
      changed = false;
      return 'Couldn’t save that — the ignored list didn’t persist. '
          'Nothing changed.';
    }
    return '$_target is back in my summaries.';
  }

  @override
  Future<String> revert() async {
    _setIgnored(_target, _wasIgnored);
    await _store.saveIgnored(_state.ignored);
    return _wasIgnored
        ? 'Undone — ignoring $_target again.'
        : 'Undone — $_target is still back in my summaries.';
  }

  void _setIgnored(String target, bool ignored) {
    _state.ignored = _node
        ? _state.ignored.copyWith(
            nodes: ignored
                ? {..._state.ignored.nodes, target}
                : _state.ignored.nodes
                    .where((n) => n != target)
                    .toSet(),
          )
        : _state.ignored.copyWith(
            links: ignored
                ? {..._state.ignored.links, target}
                : _state.ignored.links
                    .where((l) => l != target)
                    .toSet(),
          );
  }
}

/// Corrections that mean "this was not a threat" get a
/// false-alarm triage verdict through the UI's own triage path
/// (never a delete, never a reclassification). Pure re-labels
/// (interference / passing / lingering) get the label only.
const _nonThreatCorrections = {
  'not_drone',
  'false_alarm',
  'person',
  'vehicle',
  'animal',
  'bird',
};

class _CorrectLabelCommand extends ChatCommand {
  _CorrectLabelCommand(
    this._surface,
    this._store,
    this._classifier,
    this._correction,
  )   : _event = _surface.latestEvent,
        _wasTriaged = _surface.latestEvent == null
            ? false
            : _surface.isTriagedFalseAlarm(_surface.latestEvent!.id);
  final ChatActionSurface _surface;
  final ChatHarnessStore _store;
  final ChatClassifierSource _classifier;
  final String _correction;

  // Captured eagerly at build time — the "latest" event must be
  // the one the operator was looking at, not a newer arrival, and
  // the pre-apply triage verdict is what undo restores exactly.
  final ChatEventSummary? _event;
  final bool _wasTriaged;
  bool _triaged = false;

  @override
  String get description => 'Label latest event “$_correction”';
  @override
  String get undoDescription => 'Remove the label';

  @override
  Future<String> apply() async {
    final event = _event;
    if (event == null) return 'No events yet — nothing to correct.';
    final verdict = _classifier.latestVerdict();
    final saved = await _store.appendLabel(ChatLabelRecord(
      eventId: event.id,
      modelLabel: verdict?.label ?? event.aiLabel,
      modelConfidence: verdict?.confidence ?? event.aiConfidence,
      correction: _correction,
      timestamp: DateTime.now(),
    ));
    if (!saved) {
      changed = false;
      return 'Couldn’t save that label — storage failed. '
          'Nothing changed.';
    }
    if (_nonThreatCorrections.contains(_correction) &&
        !_surface.isTriagedFalseAlarm(event.id)) {
      _triaged = await _surface.triageAsFalseAlarm(event.id);
    }
    return 'Saved — latest event labelled “$_correction” '
        '(model said ${verdict?.label ?? event.aiLabel ?? 'nothing yet'}). '
        'Labels are collected for later training; the model never '
        'changes at runtime.';
  }

  @override
  Future<String> revert() async {
    final event = _event;
    if (event == null) return 'Nothing to remove.';
    final removed = await _store.removeLastLabelFor(event.id);
    // Restore the exact pre-apply verdict. If this command was
    // the one that triaged, untriage only while it is still a
    // false alarm — an operator "acked" verdict in between wins
    // and is left alone. If it was already a false alarm before
    // this command, restore that verdict the same way.
    if (_triaged && _surface.isTriagedFalseAlarm(event.id)) {
      await _surface.triageAsFalseAlarm(event.id);
    } else if (_wasTriaged && !_surface.isTriagedFalseAlarm(event.id)) {
      await _surface.triageAsFalseAlarm(event.id);
    }
    if (!removed) {
      return 'Undone, but the saved label could not be removed '
          'from storage.';
    }
    return 'Undone — label removed.';
  }
}

class _ViewFilterCommand extends ChatCommand {
  _ViewFilterCommand(this._state, this._filter) : _old = _state.viewFilter;
  final ChatHarnessMutableState _state;
  final String _filter;

  // Captured eagerly — see _SensitivityStepCommand.
  final String _old;

  @override
  String get description => 'Show only $_filter';
  @override
  String get undoDescription => 'Restore view filter';

  @override
  Future<String> apply() async {
    if (_filter == _old) {
      changed = false;
      return _filter == 'all'
          ? 'Already showing everything — nothing changed.'
          : 'Already showing only $_filter tracks — nothing changed.';
    }
    _state.viewFilter = _filter;
    return _filter == 'all'
        ? 'Showing everything.'
        : 'Showing only $_filter tracks.';
  }

  @override
  Future<String> revert() async {
    _state.viewFilter = _old;
    return _old == 'all'
        ? 'Undone — showing everything.'
        : 'Undone — showing only $_old tracks.';
  }
}

class _GpsOriginCommand extends ChatCommand {
  _GpsOriginCommand(this._surface) : _old = _surface.gpsOrigin;
  final ChatActionSurface _surface;

  // Captured eagerly — see _SensitivityStepCommand.
  final ({double lat, double lon})? _old;

  @override
  String get description => 'Set GPS origin here';
  @override
  String get undoDescription => 'Restore GPS origin';

  @override
  Future<String> apply() async {
    final ok = await _surface.setGpsOriginHere();
    if (!ok) {
      // No fix acquired: report the failure honestly and push
      // nothing onto the undo stack — there is nothing to undo.
      changed = false;
      final msg = _surface.gpsMessage;
      return msg.isNotEmpty ? msg : 'GPS origin not set — no fix.';
    }
    final msg = _surface.gpsMessage;
    return msg.isNotEmpty ? msg : 'GPS origin set.';
  }

  @override
  Future<String> revert() async {
    await _surface.restoreGpsOrigin(_old);
    return 'Undone — GPS origin restored.';
  }
}

/// Build the undoable command for a validated mutating [JevAction].
/// Read-only actions (status/help/undo/…) are handled by the
/// controller directly and never reach this factory. A null command
/// with a reason means the action was valid JSON but unresolvable
/// against live state (unknown radio, no event) — reported, never
/// guessed.
_ChatBuildResult _buildChatCommand(
  JevAction action,
  ChatActionSurface surface,
  ChatHarnessStore store,
  ChatHarnessMutableState state,
  ChatClassifierSource classifier,
  ChatCodeExecutor codeExecutor, {
  ChatCodeScope? codeScope,
}) {
  switch (action.name) {
    case JevActions.startMonitoring:
      return _ChatBuildResult(_StartCommand(surface), null);
    case JevActions.stopMonitoring:
      return _ChatBuildResult(_StopCommand(surface), null);
    case JevActions.sensitivityStep:
      return _ChatBuildResult(
        _SensitivityStepCommand(
          surface,
          action.args['direction'] == 'down',
          action.args['steps'] as int,
        ),
        null,
      );
    case JevActions.setThreshold:
      return _ChatBuildResult(
        _SetThresholdCommand(
          surface,
          (action.args['dip_db'] as num?)?.toDouble(),
          (action.args['wifi_db'] as num?)?.toDouble(),
        ),
        null,
      );
    case JevActions.setDetector:
      return _ChatBuildResult(
        _SetDetectorCommand(
          surface,
          action.args['field'] as String,
          action.args['value'] as num,
        ),
        null,
      );
    case JevActions.setSetting:
      return _ChatBuildResult(
        _SetSettingCommand(
          surface,
          action.args['setting'] as String,
          action.args['value'] as Object,
        ),
        null,
      );
    case JevActions.setRadioEnabled:
      final ref = action.args['radio'] as String;
      final index = surface.findRadioIndex(ref);
      if (index < 0) {
        final known = surface.radios.map((r) => r.displayLabel).join(', ');
        return _ChatBuildResult(
          null,
          'I don’t know a radio called “$ref”.'
          '${known.isEmpty ? ' No radios are configured yet.' : ' Radios: $known.'}',
        );
      }
      return _ChatBuildResult(
        _SetRadioCommand(
          surface,
          index,
          action.args['enabled'] as bool,
          surface.radios[index].displayLabel,
          surface.radios[index].enabled,
        ),
        null,
      );
    case JevActions.setGpsOriginHere:
      return _ChatBuildResult(_GpsOriginCommand(surface), null);
    case JevActions.ignoreNode:
    case JevActions.unignoreNode:
      final nodeTarget = action.args['node'] as String;
      final node = chatResolveTarget(nodeTarget, surface.nodeIds);
      if (node == null) {
        return _ChatBuildResult(
          null,
          'I don’t know a node called “$nodeTarget”.',
        );
      }
      return _ChatBuildResult(
        action.name == JevActions.ignoreNode
            ? _IgnoreCommand(state, store, true, node)
            : _UnignoreCommand(state, store, true, node),
        null,
      );
    case JevActions.ignoreLink:
    case JevActions.unignoreLink:
      final linkTarget = action.args['link'] as String;
      final link = chatResolveTarget(linkTarget, surface.linkKeys);
      if (link == null) {
        return _ChatBuildResult(
          null,
          'I don’t know a link called “$linkTarget”.',
        );
      }
      return _ChatBuildResult(
        action.name == JevActions.ignoreLink
            ? _IgnoreCommand(state, store, false, link)
            : _UnignoreCommand(state, store, false, link),
        null,
      );
    case JevActions.correctLabel:
      if (surface.latestEvent == null) {
        return const _ChatBuildResult(
          null,
          'No events yet — nothing to correct.',
        );
      }
      return _ChatBuildResult(
        _CorrectLabelCommand(
          surface,
          store,
          classifier,
          action.args['correction'] as String,
        ),
        null,
      );
    case JevActions.setViewFilter:
      return _ChatBuildResult(
        _ViewFilterCommand(state, action.args['filter'] as String),
        null,
      );
    case JevActions.runDart:
      // Routed to the interpreter (chat_code_exec.dart): the
      // snippet runs against the bridged safe surface only,
      // snapshot-before / restore-on-failure, every run logged. A failed run changes nothing and
      // pushes nothing onto the undo stack.
      return _ChatBuildResult(
        buildRunDartCommand(
          action.args['code'] as String,
          surface,
          codeExecutor,
          scope: codeScope,
        ),
        null,
      );
    default:
      return const _ChatBuildResult(
        null,
        'That action isn’t executable here.',
      );
  }
}

// ------------------------------------------------------------------
// Controller: owns the transcript, the pending confirm, and the
// undo stack. The page is a thin view over this object.
// ------------------------------------------------------------------

/// Autopilot report provider, wired by the page: returns the
/// one-line summary of what the autopilot tuned by itself. Null
/// when the page has no autopilot (tests, bare controller).
typedef ChatAutopilotReport = Future<String> Function();

/// Split a link key into its two node ends. Real keys use ' → '
/// ([LinkSample.linkKey]); ASCII '->' is accepted as a fallback
/// for older/stale keys. Shared by the controller status filter
/// and the AppState adapter's driver lookup.
List<String> chatSplitLinkKey(String linkKey) {
  final arrow = linkKey.split(' → ');
  if (arrow.length > 1) return arrow;
  return linkKey.split('->');
}

class ChatHarnessController extends ChangeNotifier {
  ChatHarnessController({
    required this.surface,
    required this.classifier,
    required this.store,
    this.autopilotReport,
    this.producer = const RuleBasedChatProducer(),
    this.onChatDrivenChange,
    this.vision,
    ChatCodeExecutor? codeExecutor,
    this.skillEngine,
  }) : codeExecutor = codeExecutor ?? DartEvalChatCodeExecutor();

  /// Skills layer (Dec 11, 2026): built-in micro-skills +
  /// user-loaded packs, routed in Dart, gated at execution.
  /// Null in bare controllers/tests = pre-skills behaviour,
  /// byte for byte. The page wires the real engine.
  final SkillEngine? skillEngine;

  /// Skill that produced the pending confirm action, for the
  /// skill-action log when it executes.
  SkillPack? _pendingSkill;

  /// Header label for the active skill, or null when no skill
  /// routed on the last turn.
  String? get activeSkillLabel => skillEngine?.activePack?.headerLabel;

  final ChatActionSurface surface;
  final ChatClassifierSource classifier;
  final ChatHarnessStore store;
  final ChatAutopilotReport? autopilotReport;

  /// The `run_dart` interpreter. Defaults to the real dart_eval
  /// executor (no-op log sink); the page passes one wired to the
  /// file log. Tests pass a fake or a memory-logged executor.
  final ChatCodeExecutor codeExecutor;

  /// Code-execution kill-switch: the operator-facing off switch,
  /// persisted via the store, default ON per the FULL-scope
  /// operator decision (Dec 9, 2026). Loaded in [init]. When
  /// false, `run_dart` is refused in [_execute] (and the refusal
  /// is logged as a rejected run) even though an engine is wired.
  /// Flip it with [setCodeExecEnabled]; the page shows a switch.
  ///
  /// DELIBERATELY UNREACHABLE from chat, by design — do not
  /// "fix" this: `codeExecEnabled` is NOT in [chatSettingSpecs]
  /// and no Jev action flips it, so neither the model nor a
  /// snippet can re-enable its own kill-switch, and it is not
  /// undoable through chat. The ONLY way to change it is the
  /// screen Switch (chat_harness_screen.dart) calling
  /// [setCodeExecEnabled] — a human tap.
  bool codeExecEnabled = true;

  /// Explicit operator opt-in for skill-triggered code runs.
  /// Default-on does not count; see [CodeExecSwitchStore].
  bool codeExecExplicitlyOn = false;

  /// Flip the code-execution switch and persist it. The save
  /// goes FIRST: only when it lands does the in-memory value
  /// flip. A store failure keeps the old value and is logged —
  /// the session must never show OFF while the persisted value
  /// is still ON (a kill-switch that silently reverts at restart
  /// is worse than one that refuses to flip). The page switch
  /// reads [codeExecEnabled], so it snaps back on its own.
  Future<void> setCodeExecEnabled(bool value) async {
    if (codeExecEnabled == value) return;
    final switchStore = store is CodeExecSwitchStore
        ? store as CodeExecSwitchStore
        : null;
    try {
      await switchStore?.saveCodeExecEnabled(value);
    } catch (e) {
      debugPrint('Code exec switch: save failed, keeping '
          '${codeExecEnabled ? 'ON' : 'OFF'}: $e');
      notifyListeners();
      return;
    }
    codeExecEnabled = value;
    codeExecExplicitlyOn = value;
    notifyListeners();
  }

  /// Vision layer (optional, null in tests / bare controllers).
  /// Feeds the "what do you see" status line and the model snapshot
  /// with the latest person-filtered detections. Corroboration only
  /// — vision never creates a tripwire event.
  final VisionService? vision;

  /// Freshness-gated camera liveness, from the surface snapshot.
  /// True while a camera announce is fresh (60 s) or a sighting
  /// is recent — the "what camera is this" answer reads this,
  /// not the raw service.
  bool get visionConnected => surface.statusSnapshot().visionConnected;

  /// Recognized cameras, from the surface snapshot.
  List<VisionCameraState> get visionCameras =>
      surface.statusSnapshot().cameras;

  /// The brain behind the chat. Defaults to the rule-based
  /// parser; the page swaps in the Qwen producer when the model
  /// is available. Swapping producers never touches the
  /// executor, the guards, or the UI.
  final ChatIntentProducer producer;

  /// Called after a chat-driven change applies (or undoes), so
  /// the page can re-evaluate the autopilot. Null in tests / bare
  /// controllers.
  VoidCallback? onChatDrivenChange;

  final List<ChatMessage> messages = [];
  final ChatHarnessMutableState _state = ChatHarnessMutableState();
  final List<ChatCommand> _undoStack = [];
  JevAction? _pending;
  bool working = false;

  /// Inputs that arrived while another command was executing.
  /// Queued in arrival order, never dropped: with model turns
  /// taking seconds to 120 s, the window where a typed line
  /// would otherwise vanish is real. Same mechanism as the
  /// base harness branch — one queue, no second mechanism.
  final List<(String, List<ChatMessage>)> _queuedInputs = [];
  bool _initialized = false;

  /// Max integrations shown in one status reply — wired to the
  /// autopilot's statusBatchSize by the page (S8). Default 6
  /// preserves the pre-fix status output.
  int statusBatchSize = 6;

  String get viewFilter => _state.viewFilter;
  ChatIgnoredSet get ignored => _state.ignored;
  bool get canUndo => _undoStack.isNotEmpty;
  bool get hasPending => _pending != null;

  /// Cancel a pending confirm staged by skill [packName] —
  /// called when the operator disables or uninstalls that pack
  /// on the Skills screen. Returns true when a confirm was
  /// actually cancelled. (The confirm-time check in [_handle]
  /// is the backstop for any path that misses this call.)
  bool cancelPendingForSkill(String packName) {
    if (_pending == null || _pendingSkill?.name != packName) {
      return false;
    }
    skillEngine?.onSkillEvent
        ?.call(_pendingSkill, 'confirm_cancelled_pack_disabled');
    _pending = null;
    _pendingSkill = null;
    _addHarness('Pending change from the "$packName" skill '
        'cancelled — nothing changed.');
    notifyListeners();
    return true;
  }
  int get undoDepth => _undoStack.length;

  /// Load persisted state (ignored set) and post the greeting.
  /// Safe to call twice.
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    // Load both persisted bits CONCURRENTLY, not sequentially:
    // the page drives real file I/O inside a single short
    // runAsync window, and two sequential reads can starve the
    // second one of real-loop time. A switch-load failure still
    // defaults to ON; an ignored-set failure still fails init,
    // as before.
    final ignoredFuture = store.loadIgnored();
    final enabledFuture = _loadCodeExecEnabled();
    _state.ignored = await ignoredFuture;
    codeExecEnabled = await enabledFuture;
    final switchStore = store is CodeExecSwitchStore
        ? store as CodeExecSwitchStore
        : null;
    try {
      codeExecExplicitlyOn =
          await switchStore?.loadCodeExecExplicitlyOn() ?? false;
    } catch (_) {
      codeExecExplicitlyOn = false;
    }
    // Welcome carries NO volatile state claims: model loading /
    // code-exec switch state live in the header line and the
    // switch itself, refreshed live. (Dec 11, 2026 screenshot:
    // the welcome said "Qwen model loading" and "code execution
    // is turned off" while the header said QWEN READY and the
    // switch was on — a static bubble cannot track live state,
    // so it no longer tries.)
    _addHarness(
      'Hey Jeremy — I’m Outride’s assistant. I watch the links '
      'with you and explain what crosses them, plain and honest '
      'about confidence and limits.\n'
      'Try “what’s connected?”, “what just tripped?”, or just '
      'talk to me. Say “help” for the full list.'
      '${skillEngine != null ? '\nSkills are on: triage, troubleshooting, manual answers, checklists, and memory — say “perimeter bring-up checklist” or “how do I change the threshold?”.' : ''}',
    );
    notifyListeners();
  }

  /// Guarded switch load: a store without the switch capability
  /// — or a store failure — defaults to ON (the FULL-scope
  /// decision), never fails init.
  Future<bool> _loadCodeExecEnabled() async {
    final switchStore = store is CodeExecSwitchStore
        ? store as CodeExecSwitchStore
        : null;
    if (switchStore == null) return true;
    try {
      return await switchStore.loadCodeExecEnabled();
    } catch (_) {
      return true;
    }
  }

  void _addHarness(String text) {
    messages.add(ChatMessage(
      role: ChatRole.harness,
      text: text,
      timestamp: DateTime.now(),
    ));
  }

  void _addUser(String text) {
    messages.add(ChatMessage(
      role: ChatRole.user,
      text: text,
      timestamp: DateTime.now(),
    ));
  }

  /// Post a harness-side line without user input (mic unavailable,
  /// autopilot notes). Used by the page, not by parsing.
  void addHarnessMessage(String text) {
    _addHarness(text);
    notifyListeners();
  }

  /// Submit one line of text or transcribed speech. While a
  /// confirm is pending, "yes" executes it, "no" cancels it, and
  /// any other input cancels it and is handled as a fresh request.
  /// Input submitted while another command is executing is queued
  /// in arrival order — never silently dropped.
  Future<void> submit(String raw) async {
    final text = raw.trim();
    if (text.isEmpty) return;
    // History is captured BEFORE this line joins the transcript,
    // so queued inputs can never feed the model future lines or
    // duplicate the current one.
    final history = _recentHistory();
    _addUser(text);
    if (working) {
      _queuedInputs.add((text, history));
      notifyListeners();
      return;
    }
    working = true;
    notifyListeners();
    try {
      await _handle(text, history);
      while (_queuedInputs.isNotEmpty) {
        final (queuedText, queuedHistory) = _queuedInputs.removeAt(0);
        await _handle(queuedText, queuedHistory);
      }
    } finally {
      working = false;
      notifyListeners();
    }
  }

  Future<void> _handle(String text, List<ChatMessage> history) async {
    if (_pending != null) {
      // Checklist words during a pending confirm belong to the
      // checklist, not the confirm: cancel the pending action
      // (never execute it on "done") and process the word fresh.
      final normalized = ChatIntentParser.normalize(text);
      final engine = skillEngine;
      if (engine != null &&
          engine.checklistActive &&
          {'done', 'next', 'next step', 'skip', 'skip step',
           'cancel checklist', 'stop checklist'}
              .contains(normalized)) {
        if (_pendingSkill != null) {
          engine.onSkillEvent?.call(
              _pendingSkill, 'confirm_cancelled_by_checklist_word');
        }
        _pending = null;
        _pendingSkill = null;
        engine.clearForced();
        _addHarness('Pending change cancelled — nothing changed.');
        await _process(text, history);
        return;
      }
      skillEngine?.clearForced();
      // One producer call per turn: the parsed result below is
      // reused for the fresh request instead of producing twice
      // (a second inference per turn on the model path).
      final parsed = await producer.produce(
        text,
        _parseContext(),
        _modelSnapshot(),
        history: history,
      );
      if (parsed is ParsedConfirmation) {
        final pending = _pending!;
        final pendingSkill = _pendingSkill;
        _pending = null;
        _pendingSkill = null;
        if (parsed.confirmed) {
          // A pack disabled or uninstalled while its confirm was
          // staged must not execute on the operator's yes — the
          // disable already revoked the power being confirmed.
          final engine = skillEngine;
          if (pendingSkill != null &&
              engine != null &&
              (!pendingSkill.enabled ||
                  engine.packByName(pendingSkill.name) !=
                      pendingSkill)) {
            engine.onSkillEvent?.call(
                pendingSkill, 'confirm_refused_pack_disabled');
            _addHarness('Cancelled — the "${pendingSkill.name}" '
                'skill was disabled or uninstalled, so its '
                'pending change was not run. Nothing changed.');
            return;
          }
          if (pendingSkill != null) {
            skillEngine?.recordAction(pendingSkill, pending);
          }
          await _execute(pending, skill: pendingSkill);
        } else {
          _addHarness('Cancelled — nothing changed.');
        }
        return;
      }
      // Anything else cancels the pending confirm first, then is
      // handled as a fresh request. "stop" while a confirm is
      // pending means cancel — never execute a big change on an
      // ambiguous word.
      if (_pendingSkill != null) {
        skillEngine?.onSkillEvent
            ?.call(_pendingSkill, 'confirm_bypassed_by_new_input');
      }
      _pending = null;
      _pendingSkill = null;
      _addHarness('Cancelled — nothing changed.');
      await _dispatchParsed(text, parsed);
      return;
    }
    await _process(text, history);
  }

  ChatModelSnapshot _modelSnapshot() => buildChatModelSnapshot(
        surface,
        visionDetections: vision?.snapshotDetections() ?? const [],
      );

  ChatParseContext _parseContext() {
    final radios = surface.radios;
    return ChatParseContext(
      nodeIds: surface.nodeIds,
      linkKeys: surface.linkKeys,
      radioRefs: [
        for (final r in radios) ...[
          r.label.toLowerCase(),
          r.driverId.toLowerCase(),
          r.address.toLowerCase(),
          'radio ${r.index + 1}',
        ],
      ],
      hasEvents: surface.latestEvent != null,
    );
  }

  /// Last few transcript lines, captured at submit time before the
  /// current line is added, for conversational follow-ups
  /// ("what about that one?").
  List<ChatMessage> _recentHistory() {
    final prior = List<ChatMessage>.of(messages);
    return prior.length <= 8 ? prior : prior.sublist(prior.length - 8);
  }

  /// Gate a deterministic turn under an explicitly invoked
  /// [forced] pack that is not the handler's own pack. Returns
  /// the audit name + refusal text, or null when the turn may
  /// proceed. Read-only deterministic answers (triage, manual,
  /// troubleshooting, recall) pass; anything that dispatches
  /// or stages a mutation must be inside the invoked pack's
  /// manifest — a checklist's later steps dispatch under the
  /// checklist pack after the forced pack is consumed, so the
  /// whole checklist power set is checked up front, and a
  /// staged memory write is a mutation no Jev action names.
  ({String audit, String text})? _forcedPackRefusal(
      SkillEngine engine, SkillPack forced, SkillTurn turn) {
    final action = turn.action;
    if (action != null && !skillAllowsAction(forced, action)) {
      engine.cancelStagedFor(turn.pack.name);
      return (
        audit: action.name,
        text: skillGateRefusalText(forced, action),
      );
    }
    if (turn.pack.name == 'guided-checklists' &&
        engine.checklistActive) {
      final probes = <JevAction>[
        JevAction.tryCreate(JevActions.startMonitoring, {})!,
        JevAction.tryCreate(JevActions.setGpsOriginHere, {})!,
        JevAction.tryCreate(JevActions.setSetting,
            {'setting': 'alerts_enabled', 'value': true})!,
        JevAction.tryCreate(JevActions.speakTest, {})!,
      ];
      for (final probe in probes) {
        if (!skillAllowsAction(forced, probe)) {
          engine.cancelStagedFor('guided-checklists');
          return (
            audit: probe.name,
            text: '${skillGateRefusalText(forced, probe)} '
                'The checklist was not started.',
          );
        }
      }
    }
    if (turn.pack.name == 'operator-memory' &&
        engine.hasPendingMemoryWrite) {
      engine.cancelStagedFor('operator-memory');
      return (
        audit: 'memory_write',
        text: 'The "${forced.name}" skill is not allowed to '
            'save operator memory — nothing was staged. Say '
            '"no skill" plus your command to run it without '
            'the skill.',
      );
    }
    return null;
  }

  Future<void> _process(String text, List<ChatMessage> history) async {
    final engine = skillEngine;
    if (engine == null) {
      final parsed = await producer.produce(
        text,
        _parseContext(),
        _modelSnapshot(),
        history: history,
      );
      await _dispatchParsed(text, parsed);
      return;
    }

    // Hard guards FIRST, before any skill handling: a forbidden
    // request is refused exactly as without skills, whatever
    // skill is active or whatever its body says. Skill text is
    // untrusted guidance; it cannot talk past this check.
    final refusal = chatGuardCheck(ChatIntentParser.normalize(text));
    if (refusal != null) {
      engine.activePack = null;
      engine.clearForced();
      _addHarness(chatRefusalText(refusal));
      return;
    }

    var effectiveText = text;
    var bypassSkills = false;
    final lower = text.toLowerCase().trimLeft();
    if (lower.startsWith('no skill ') || lower.startsWith('no skill:')) {
      // Operator override after a gate refusal / false route.
      bypassSkills = true;
      effectiveText = text.substring(text.toLowerCase().indexOf('skill') + 5)
          .replaceFirst(RegExp(r'^[:\s]+'), '')
          .trim();
      engine.activePack = null;
      // A bypass turn consumes any armed skill: "no skill ..."
      // must not leave a forced pack waiting for the turn after.
      engine.clearForced();
    }

    // "use the X skill to <command>" / "use skill X: <command>"
    // — arm X and run the remainder THIS turn, never drop it.
    if (!bypassSkills) {
      final explicit = parseExplicitSkillInvocation(effectiveText);
      if (explicit != null && explicit.$2.isNotEmpty) {
        final pack = engine.packByName(explicit.$1);
        if (pack != null && pack.enabled) {
          engine.forcePack(pack);
          effectiveText = explicit.$2;
        }
      }
    }
    // Pack the operator explicitly invoked — this turn's
    // remainder, or armed on the previous turn. While one is
    // set, the turn runs UNDER that pack's manifest: the
    // mutating-command yield below must not bypass it, or
    // "use the brief-only skill to stop monitoring" would run
    // unskilled past a pack that never declared the power.
    final forcedPack = bypassSkills ? null : engine.forcedPack;

    var yieldToMutating = false;
    if (!bypassSkills) {
      // Mutating-command yield: if the rule parser already
      // understood a mutating command, deterministic skill
      // handlers must not hijack it as a question — and routing
      // must not gate it under an unrelated skill either. The
      // command runs unskilled, exactly as without skills.
      // Explicit/forced invocation is the exception above.
      final ruleParsed =
          const ChatIntentParser().parse(effectiveText, _parseContext());
      yieldToMutating = forcedPack == null &&
          ((ruleParsed is ParsedAction &&
                  !skillReadOnlyActions
                      .contains(ruleParsed.action.name)) ||
              // Explicit ArcGIS phrases (gear/manual-shaped
              // "where is..." already excluded by the parser)
              // must not be hijacked by manual-answers.
              ruleParsed is ParsedArcGisQuery);
      final turn = engine.tryDeterministic(
        effectiveText,
        snapshot: surface.statusSnapshot(),
        radios: surface.radios,
        verdict: classifier.latestVerdict(),
        dipThresholdDb: surface.dipThreshold,
        verifyContext: ChecklistVerifyContext(
          snapshot: surface.statusSnapshot(),
          alertsEnabled: surface.alertsEnabled,
          gpsOriginSet: surface.gpsOrigin != null,
          cotEmitEnabled:
              surface.readSetting('cot_emit_enabled') == true,
          cotListenEnabled:
              surface.readSetting('cot_listen_enabled') == true,
        ),
        yieldToMutatingCommand: yieldToMutating,
      );
      if (turn != null) {
        // A deterministic answer consumes the forced pack —
        // only the arming turn itself leaves one set for the
        // next turn. (Leak: arm brief-only, ask a triage
        // question, and brief-only was still forced a turn
        // later.)
        if (!turn.armedForNextTurn) engine.clearForced();
        final action = turn.action;
        // Gate the remainder under the invoked pack too, not
        // just the handler's own pack: a deterministic handler
        // must not become the side door around the manifest
        // the operator explicitly invoked.
        if (forcedPack != null && forcedPack != turn.pack) {
          final refused = _forcedPackRefusal(engine, forcedPack, turn);
          if (refused != null) {
            engine.onSkillEvent
                ?.call(forcedPack, 'gate_refused:${refused.audit}');
            _addHarness(refused.text);
            return;
          }
        }
        engine.touch(turn.pack);
        if (turn.reply != null) _addHarness(turn.reply!);
        if (action != null) {
          if (!skillAllowsAction(turn.pack, action)) {
            engine.onSkillEvent
                ?.call(turn.pack, 'gate_refused:${action.name}');
            _addHarness(skillGateRefusalText(turn.pack, action));
            return;
          }
          await _dispatch(action, skill: forcedPack ?? turn.pack);
        }
        return;
      }
    }

    // Route one skill (or none) and inject its playbook.
    final route = (bypassSkills || yieldToMutating)
        ? null
        : engine.route(effectiveText);
    if (yieldToMutating) {
      engine.activePack = null;
      // Yield turns consume any forced pack as well (defense in
      // depth: yield already requires none, but a pack armed
      // inside deterministic handling must not survive it).
      engine.clearForced();
    }
    if (route?.ambiguousWith != null) {
      engine.onSkillEvent?.call(route!.pack,
          'ambiguous_route:${route.ambiguousWith!.name}');
      engine.activePack = null;
      _addHarness(
        'Two skills match that about equally: "${route!.pack.name}" '
        'and "${route.ambiguousWith!.name}". Say "use the '
        '${route.pack.name} skill" or "use the '
        '${route.ambiguousWith!.name} skill" and ask again.',
      );
      return;
    }
    final parsed = await producer.produce(
      effectiveText,
      _parseContext(),
      _modelSnapshot(),
      history: history,
      skillPrompt: route == null
          ? engine.profileOnlyPrompt()
          : engine.promptBlockFor(route.pack, effectiveText),
    );
    if (route != null && parsed is ParsedAction) {
      final action = parsed.action;
      // Execution-time gate: the manifest subset is re-enforced
      // here, not just at import. run_dart under a skill needs
      // code_exec declared (gate) AND the operator switch AND
      // the per-run confirm (both downstream, unchanged).
      if (!skillAllowsAction(route.pack, action)) {
        engine.onSkillEvent
            ?.call(route.pack, 'gate_refused:${action.name}');
        _addHarness(skillGateRefusalText(route.pack, action));
        return;
      }
      await _dispatch(action, skill: route.pack);
      return;
    }
    if (parsed is ParsedArcGisQuery &&
        (forcedPack != null || route != null)) {
      // No skill pack declares ArcGIS queries; a forced/routed
      // pack must not become the side door to a paid external
      // query. Operator override: "no skill <command>".
      final pack = forcedPack ?? route!.pack;
      engine.onSkillEvent?.call(pack, 'gate_refused:arcgis_query');
      _addHarness('The ${pack.name} skill does not declare '
          'ArcGIS queries, so I did not run that. Say '
          '"no skill ${effectiveText.trim()}" to run it unskilled.');
      return;
    }
    await _dispatchParsed(effectiveText, parsed);
  }

  /// Answer one already-produced parse: the switch _process used
  /// to own. Split out so _handle can reuse its first parse for
  /// the fresh request instead of producing a second time.
  Future<void> _dispatchParsed(String text, ParsedChatInput parsed) async {
    switch (parsed) {
      case ParsedRefusal(:final kind):
        _addHarness(chatRefusalText(kind));
      case ParsedConfirmation():
        _addHarness('Nothing waiting for a yes — what would you like to do?');
      case ParsedUnknown(:final hint):
        _addHarness(_targetHint(text, hint));
      case ParsedAction(:final action):
        await _dispatch(action);
      case ParsedArcGisQuery(:final kind, :final arg):
        try {
          _addHarness(await surface.arcGisQuery(kind, arg));
        } catch (_) {
          _addHarness('ArcGIS query failed unexpectedly — '
              'nothing was changed.');
        }
    }
  }

  /// When the parser could not resolve a named target, name the
  /// real targets instead of falling back to the generic list.
  String _targetHint(String text, String fallback) {
    final lower = text.toLowerCase();
    // A correction with no events to attach to.
    if (lower.contains('not a drone') ||
        lower.contains('false alarm') ||
        lower.startsWith('that was') ||
        lower.startsWith("that's") ||
        lower.startsWith('it was')) {
      return 'No events yet — nothing to correct.';
    }
    if (lower.contains('ignore') || lower.contains('unignore')) {
      final nodes = surface.nodeIds.join(', ');
      final links = surface.linkKeys.join(', ');
      if (surface.nodeIds.isEmpty && surface.linkKeys.isEmpty) {
        return 'Nothing to ignore yet — no nodes or links are known. '
            'Start monitoring first.';
      }
      return 'I don’t know that node or link.\n'
          'Nodes: ${nodes.isEmpty ? 'none yet' : nodes}\n'
          'Links: ${links.isEmpty ? 'none yet' : links}';
    }
    if (lower.contains('radio')) {
      final known = surface.radios.map((r) => r.displayLabel).join(', ');
      return 'I don’t know that radio.'
          '${known.isEmpty ? ' No radios are configured yet.' : ' Radios: $known.'}';
    }
    return fallback;
  }

  Future<void> _dispatch(JevAction action, {SkillPack? skill}) async {
    if (skill != null && !jevNeedsConfirm(action)) {
      skillEngine?.recordAction(skill, action);
    }
    switch (action.name) {
      case JevActions.undo:
        await undo();
        return;
      case JevActions.status:
        _addHarness(_statusText());
        return;
      case JevActions.cameraStatus:
        _addHarness(_cameraAnswer());
        return;
      case JevActions.help:
        _addHarness(skillEngine == null
            ? chatHelpText
            : '$chatHelpText\n'
                '• Skills: "triage that contact", "Silvus won\'t '
                'connect", "how do I ...?" (manual, with citations), '
                '"perimeter bring-up checklist", "remember that ...". '
                'Load your own packs on the Skills screen; say '
                '"use the <name> skill" to invoke one.');
        return;
      case JevActions.explain:
        _addHarness(_explainText(action.args['topic'] as String?));
        return;
      case JevActions.autopilotReport:
        final reporter = autopilotReport;
        if (reporter == null) {
          _addHarness('Autopilot reporting isn’t wired up on this page.');
        } else {
          _addHarness(await reporter());
        }
        return;
      case JevActions.chat:
        _addHarness((action.args['reply'] as String).trim());
        return;
      case JevActions.speakTest:
        surface.speakTest();
        _addHarness(
          'Voice test spoken — if you heard nothing, voice alerts '
          'may be off or muted.',
        );
        return;
    }
    if (jevNeedsConfirm(action)) {
      _pending = action;
      _pendingSkill = skill;
      _addHarness(
        '${_describeAction(action)} — say yes to confirm, no to cancel.',
      );
      return;
    }
    await _execute(action, skill: skill);
  }

  Future<void> _execute(JevAction action, {SkillPack? skill}) async {
    // Kill-switch gate (execute time): when the operator switch
    // is OFF, `run_dart` is refused like the disabled engine —
    // no command is built, nothing runs, nothing is pushed onto
    // the undo stack — and the refusal is logged as a rejected
    // run. The confirm still happened first (run_dart always
    // asks); the gate is what the confirm approves against.
    // An unavailable engine keeps its own honest answer via the
    // normal path below, so the gate only fires when an engine
    // is wired and available.
    if (action.name == JevActions.runDart &&
        codeExecutor.available &&
        !codeExecEnabled) {
      final code = action.args['code'] as String;
      const refusal = 'Code execution is turned off by the operator switch.';
      final executor = codeExecutor;
      if (executor is DartEvalChatCodeExecutor) {
        try {
          await executor.logRejectedRun(code, refusal);
        } catch (_) {}
      }
      _addHarness(
        'Code execution is turned off — flip the switch on the chat '
        'page to turn it back on. Jev JSON actions still work.',
      );
      notifyListeners();
      return;
    }
    // Skill-triggered code is stricter than operator code: the
    // switch must be EXPLICITLY on (default-on does not count),
    // and the bridge is scoped to the pack's declared powers.
    if (action.name == JevActions.runDart &&
        skill != null &&
        !codeExecExplicitlyOn) {
      skillEngine?.onSkillEvent
          ?.call(skill, 'run_dart_refused_switch_not_explicit');
      _addHarness(
        'The "${skill.name}" skill asked to run code, but code '
        'execution has not been explicitly switched on. Flip the '
        'code-execution switch in the AI header to allow '
        'skill-triggered code. Nothing ran.',
      );
      notifyListeners();
      return;
    }
    final built = _buildChatCommand(
      action,
      surface,
      store,
      _state,
      classifier,
      codeExecutor,
      codeScope: skill == null
          ? null
          : ChatCodeScope(
              actions: skill.manifest.permissions.actions,
              settings: skill.manifest.permissions.settings,
            ),
    );
    final command = built.command;
    if (command == null) {
      _addHarness(built.reason ?? 'That didn’t work — nothing changed.');
      return;
    }
    try {
      final reply = await command.apply();
      if (command.changed) {
        _undoStack.add(command);
        if (_undoStack.length > 20) _undoStack.removeAt(0);
        onChatDrivenChange?.call();
      }
      _addHarness(reply);
    } catch (e) {
      // A multi-setter command can throw halfway (first half
      // persisted, no undo entry yet) — never report "nothing
      // changed" for that. Roll the command back best-effort and
      // say what happened.
      var rolledBack = false;
      try {
        await command.revert();
        rolledBack = true;
      } catch (_) {}
      _addHarness(
        rolledBack
            ? 'That didn’t work — ${_cleanError(e)} I rolled back the '
                'part that applied, so nothing changed.'
            : 'That didn’t work — ${_cleanError(e)} The rollback '
                'failed too — check the setting before continuing.',
      );
    }
    notifyListeners();
  }

  /// User-facing error text: strip the raw Dart exception prefix
  /// ("Bad state: ", "Invalid argument(s): ") — the operator
  /// needs the reason, not the exception type.
  static String _cleanError(Object e) {
    final s = '$e';
    return s.replaceFirst(
      RegExp(r'^(Bad state: |StateError: |Invalid argument\(s\): )'),
      '',
    );
  }

  /// Undo the last change. Explicit operator action: it never asks
  /// for a confirm itself.
  Future<void> undo() async {
    if (_undoStack.isEmpty) {
      _addHarness('Nothing to undo.');
      return;
    }
    final command = _undoStack.removeLast();
    try {
      _addHarness(await command.revert());
      onChatDrivenChange?.call();
    } catch (e) {
      _addHarness('Undo didn’t work — ${_cleanError(e)}');
    }
    notifyListeners();
  }

  /// One-line description of a pending action for the confirm prompt.
  String _describeAction(JevAction action) {
    final a = action.args;
    switch (action.name) {
      case JevActions.stopMonitoring:
        return 'Stop monitoring';
      case JevActions.sensitivityStep:
        return 'Sensitivity ${a['direction']} ${a['steps']} step'
            '${(a['steps'] as int) > 1 ? 's' : ''}';
      case JevActions.setThreshold:
        final parts = <String>[
          if (a['dip_db'] != null)
            'RF threshold to ${_fmtDb((a['dip_db'] as num).toDouble())} dB',
          if (a['wifi_db'] != null)
            'Wi-Fi threshold to ${_fmtDb((a['wifi_db'] as num).toDouble())} dB',
        ];
        return 'Set ${parts.join(' and ')}';
      case JevActions.setDetector:
        return 'Set ${a['field']} to ${a['value']} (takes effect when '
            'monitoring restarts)';
      case JevActions.setSetting:
        final spec = chatSettingSpecs[a['setting'] as String]!;
        final v = a['value'];
        return 'Turn ${spec.label} ${v is bool ? (v ? 'on' : 'off') : 'to $v'}';
      case JevActions.setRadioEnabled:
        final index = surface.findRadioIndex(a['radio'] as String);
        final label =
            index >= 0 ? surface.radios[index].displayLabel : a['radio'];
        return '${(a['enabled'] as bool) ? 'Enable' : 'Disable'} radio $label';
      case JevActions.ignoreNode:
        return 'Ignore node ${a['node']} in my summaries (the tripwire '
            'still watches it)';
      case JevActions.ignoreLink:
        return 'Ignore link ${a['link']} in my summaries (the tripwire '
            'still watches it)';
      case JevActions.unignoreNode:
        return 'Stop ignoring node ${a['node']} in my summaries';
      case JevActions.unignoreLink:
        return 'Stop ignoring link ${a['link']} in my summaries';
      case JevActions.setGpsOriginHere:
        return 'Set the GPS origin to your current position';
      case JevActions.runDart:
        // FULL code in the confirm — the operator approves
        // exactly what will run, never a 40-char preview.
        return 'Run Dart code:\n${a['code']}';
      default:
        return 'Do that';
    }
  }

  String _shortLink(String linkKey) =>
      linkKey.length <= 28 ? linkKey : '${linkKey.substring(0, 25)}…';

  /// Short status answer from the live snapshot. Never invents:
  /// every line comes from the surface, the classifier, or the
  /// harness's own filter/ignored state.
  /// Harness-written explanation for the `explain` action
  /// (operator training pack, Dec 11 2026). Facts come from live
  /// state only; the standing text carries the honest limits.
  /// Short, plain, tactical; confidence and limits stated; never
  /// invents a track, device, or reading.
  String _explainText(String? topic) {
    final s = surface.statusSnapshot();
    switch (topic) {
      case 'capabilities':
        return chatCapabilitiesText;
      case 'cooperative':
        return 'Cooperative tracks are broadcasts a craft makes '
            'about itself — ADS-B, AIS, Remote ID, DroneID. They '
            'only corroborate: all of them together add one small '
            'confidence vote to a track, they never start a '
            'confirmed alert, and they never veto the RF tripwire. '
            'Identity is a claim and can be spoofed. An RF-silent '
            'drone emits none of these, so no cooperative track '
            'never means nothing is there.';
      case 'noise':
        return 'LIKELY NOISE means the disturbance shape looks '
            'more like clutter than an aircraft. The alert still '
            'stands — the flag never drops it and never lowers '
            'confidence below the RF baseline. Treat it as '
            '"probably nothing, still shown", not as cleared.';
      case 'vision':
        final line = vision?.visionSummaryLine() ?? '';
        return '${line.isEmpty ? 'No vision event right now.' : line}\n'
            'Vision is corroboration only: it says what class of '
            'thing moved and which direction — inbound, outbound, '
            'or across. Object class only, never a person, never '
            'facial recognition, and never a distance or range.';
      case 'limits':
        return 'Honest limits: two nodes cannot triangulate — '
            'tracking needs 3 or more positioned nodes. GPS '
            'receivers cannot see drones. An RF-silent fiber-optic '
            'FPV drone is invisible to this stack. This is an '
            'instrumented ground field, not high-altitude '
            'overflight cover. Size, distance, speed, and heading '
            'are estimates with confidence, never identifications.';
      case 'troubleshoot':
        if (s.driverCount == 0) {
          return 'No radios or drivers are connected yet. Check: '
              'monitoring started (big Start button), radio '
              'plugged in or on the same network, and the device '
              'listed under DEVICES / BLUETOOTH / WI-FI / TUNNELS '
              'on the home page. Auto-connect picks up known '
              'devices; a full LAN scan is one tap, never '
              'automatic. Say "what\'s connected" and I will list '
              'exactly what I see.';
        }
        return 'I see ${s.driverCount} radio(s) and '
            '${s.linkCount} link(s); monitoring is '
            '${s.polling ? 'STARTED' : 'STOPPED'}. If a device is '
            'missing, check it is powered, on the same network, '
            'and listed on the home page under DEVICES / '
            'BLUETOOTH / WI-FI / TUNNELS.';
      case 'alert':
      default:
        final latest = s.latestEvent;
        if (latest == null) {
          final disturbed = s.disturbedLinks.isEmpty
              ? 'nothing has disturbed a link'
              : '${s.disturbedLinks.length} link(s) disturbed '
                  'but no confirmed event yet';
          return 'No alert yet — $disturbed. '
              'Monitoring is ${s.polling ? 'STARTED' : 'STOPPED'} '
              '(${s.simulatedMode ? 'SIMULATED' : 'LIVE'}) with '
              '${s.linkCount} link(s) watched. When something '
              'crosses a link I will report size estimate, dip '
              'depth, and the disturbance class with confidence.';
        }
        final verdict = classifier.latestVerdict();
        final buf = StringBuffer(
          'Latest alert${s.simulatedMode ? ' [SIMULATED]' : ''}: '
          '${_shortLink(latest.linkKey)} · size '
          '${latest.sizeEstimate} (estimate) · dip '
          '-${latest.dipDepth.toStringAsFixed(0)} dB. ',
        );
        if (verdict != null) {
          buf.write(
            'Disturbance class: ${verdict.label} at '
            '${(verdict.confidence * 100).toStringAsFixed(0)}% — '
            'an estimate from a synthetic-trained classifier '
            '(passing, lingering, interference, or fault), never '
            'an identification. ',
          );
        } else {
          buf.write('No AI label yet. ');
        }
        buf.write(
          'The RF tripwire is the detection authority; '
          'cooperative feeds and vision only corroborate. '
          'Tracking needs 3+ positioned nodes — with fewer, '
          'treat position, speed, and heading as rough.',
        );
        return buf.toString();
    }
  }

  String _statusText() {
    final s = surface.statusSnapshot();
    final verdict = classifier.latestVerdict();
    final buf = StringBuffer();
    buf.write(
      'Monitoring: ${s.polling ? 'STARTED' : 'STOPPED'} '
      '(${s.simulatedMode ? 'SIMULATED' : 'LIVE'}) · '
      'Radios: ${s.driverCount} · Links: ${s.linkCount}',
    );
    final filter = _state.viewFilter;
    final disturbed = s.disturbedLinks.where((l) {
      // Ignored links hide; an ignored node hides its links too —
      // the summary is the harness's, never the tripwire's. Real
      // link keys use ' → '; ASCII '->' is a fallback only.
      if (_state.ignored.links.contains(l)) return false;
      if (chatSplitLinkKey(l).any(_state.ignored.nodes.contains)) {
        return false;
      }
      return filter == 'all' ||
          (s.linkDrivers[l] ?? '').toLowerCase() == filter;
    }).toList();
    if (disturbed.isEmpty) {
      buf.write('\nDisturbed links: none');
    } else {
      buf.write(
        '\nDisturbed links: ${disturbed.map(_shortLink).join(', ')}',
      );
    }
    final latest = s.latestEvent;
    if (latest == null) {
      buf.write('\nLatest event: none yet.');
    } else {
      buf.write(
        '\nLatest event: ${_shortLink(latest.linkKey)} · '
        'size ${latest.sizeEstimate} · dip -${latest.dipDepth.toStringAsFixed(0)}',
      );
      if (verdict != null) {
        buf.write(
          ' · AI: ${verdict.label} '
          '${(verdict.confidence * 100).toStringAsFixed(0)}% EST',
        );
      } else if (latest.aiLabel != null) {
        buf.write(' · AI: ${latest.aiLabel} EST');
      } else {
        buf.write(' · AI: no label yet');
      }
    }
    if (!classifier.modelAvailable) {
      buf.write(
        '\nAI model not loaded — controls still work, labels still saved.',
      );
    }
    final shown = s.integrations
        .where((i) =>
            filter == 'all' ||
            i.kind.toLowerCase() == filter ||
            i.label.toLowerCase().contains(filter))
        .take(statusBatchSize)
        .map((i) => '${i.label} (${i.status})')
        .join(', ');
    if (shown.isNotEmpty) buf.write('\nConnected: $shown');
    if (!_state.ignored.isEmpty) {
      buf.write(
        '\nIgnored in my summaries: '
        '${[..._state.ignored.nodes, ..._state.ignored.links].join(', ')} '
        '(tripwire still watches them)',
      );
    }
    if (filter != 'all') buf.write('\nView filter: only $filter.');
    final visionLine = vision?.visionSummaryLine() ?? '';
    if (visionLine.isNotEmpty) buf.write('\n$visionLine');
    return buf.toString();
  }

  /// Camera status for the camera answer, from snapshot data
  /// only. Same rules as [VisionService.cameraStatusFor]: a
  /// stale announce reads 'standby' (the bridge is gone, not
  /// just its detector), a sighting in view reads 'live', a
  /// fresh failing detector reads 'error', otherwise
  /// 'connected'.
  String _cameraStatus(VisionCameraState c, List<VisionDetection> inView) {
    if (c.isStale) return 'standby';
    if (inView.any((d) => d.source == c.sensorId)) return 'live';
    if (c.isFailing) return 'error';
    return 'connected';
  }

  /// One-line detail for the camera answer, from snapshot data
  /// only. Same rules as [VisionService.cameraDetailFor]: a
  /// stale announce reads 'gone quiet — last announce <age>',
  /// never 'nothing in view' — an empty view and a dead bridge
  /// are different facts.
  String _cameraDetail(VisionCameraState c, List<VisionDetection> inView) {
    final n = inView.where((d) => d.source == c.sensorId).length;
    if (n > 0) return '$n in view';
    if (!c.isStale && c.isFailing) {
      final e = c.detectorErrors;
      return e > 0 ? 'detector failing — $e tick errors' : 'detector failing';
    }
    if (c.isStale) {
      return 'gone quiet — last announce '
          '${visionAgeString(DateTime.now().difference(c.lastAnnounceAt))}';
    }
    return 'nothing in view';
  }

  /// "What camera is this" — the rule-based camera answer, from
  /// the snapshot's camera list. Identity, capabilities, what it
  /// sees, and its settings as the app knows them — nothing
  /// invented. Settings honesty: the detector model, confidence
  /// threshold, heading, and resolution live on the BRIDGE
  /// command line (the host PC), not in the app — the answer
  /// says which of those the snapshot actually knows and that
  /// the rest are set where the bridge runs.
  String _cameraAnswer() {
    final s = surface.statusSnapshot();
    final cameras = s.cameras;
    if (cameras.isEmpty) {
      return 'No camera recognized yet — start the vision bridge '
          '(vision_bridge.py --backend oak, or --backend jetson '
          'for any USB camera) and add the SENSOR BUS driver in '
          'Radios & Networks. The bridge announces the camera on '
          'start, and I’ll tell you what it is.';
    }
    final buf = StringBuffer();
    for (final c in cameras) {
      final info = c.camera;
      buf.write('${info.name} — ${info.kind == 'oak'
          ? 'Luxonis OAK-D Pro (DepthAI)'
          : info.kind == 'uvc'
              ? 'generic USB camera (UVC)'
              : info.kind}');
      buf.write(
        info.hasOnboardAi
            ? ', detection runs on the camera'
            : info.kind == 'uvc'
                ? ', motion-only (no class detector yet)'
                : ', detection runs on the host',
      );
      if (info.hasDepth) buf.write(', stereo depth');
      if (info.hfovDeg != null) {
        buf.write(', ${info.hfovDeg!.toStringAsFixed(0)}° field of view');
      }
      if (info.resolution != null) {
        buf.write(', ${info.resolution!.$1}×${info.resolution!.$2}');
      }
      if (c.headingDeg != null) {
        buf.write(', facing ${c.headingDeg!.toStringAsFixed(0)}° '
            '(${compassPoint(c.headingDeg!)})');
      }
      buf.write(' — ${_cameraStatus(c, s.vision)}');
      final detail = _cameraDetail(c, s.vision);
      if (detail.isNotEmpty) buf.write(' · $detail');
      buf.write('\n');
    }
    // What it sees right now (same list as "what do you see").
    if (s.vision.isEmpty) {
      buf.write('Nothing in view right now.');
    } else {
      final first = s.vision.first;
      buf.write(
        'In view now: ${s.vision.length} — ${first.cocoClass} '
        '${(first.confidence * 100).toStringAsFixed(0)}%',
      );
      if (first.bearingDeg != null && first.bearingIsCompass) {
        buf.write(' at ${first.bearingDeg!.toStringAsFixed(0)}° '
            '(${compassPoint(first.bearingDeg!)})');
      } else if (first.bearingDeg != null) {
        buf.write(' ${first.bearingDeg! >= 0 ? 'right' : 'left'} '
            '${first.bearingDeg!.abs().toStringAsFixed(0)}° of camera centre');
      }
      switch (first.direction) {
        case VisionDirection.inbound:
          buf.write(', inbound');
        case VisionDirection.outbound:
          buf.write(', outbound');
        case VisionDirection.lateral:
          buf.write(', moving across');
        case VisionDirection.unknown:
          break;
      }
      if (first.simulated) buf.write(' [SIMULATED]');
    }
    buf.write(
      '\nSettings live on the bridge (the host PC), not in the '
      'app: detector model, confidence threshold, camera heading, '
      'and resolution are set on the vision_bridge.py command '
      'line. What I know from the feed is above — ask me "what do '
      'you see?" for the live view.',
    );
    return buf.toString().trim();
  }
}
