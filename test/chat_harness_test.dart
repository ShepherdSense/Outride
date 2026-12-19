/// Chat harness tests: Jev JSON validation, rule-based parsing,
/// hard guards (including the alert-presentation distinction),
/// undo, the label flow, and a simulated chat session.
///
/// The fake surface implements the whole [ChatActionSurface] so
/// the controller is exercised exactly as the page drives it — no
/// AppState in these tests.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_harness.dart';

class FakeClassifier implements ChatClassifierSource {
  FakeClassifier({this.available = true, this.verdict});

  bool available;
  ClassifierVerdict? verdict;

  @override
  bool get modelAvailable => available;

  @override
  String get modelName => 'disturbance classifier (synthetic-trained)';

  @override
  ClassifierVerdict? latestVerdict() => verdict;
}

class FakeSurface implements ChatActionSurface {
  double dip = 6.0;
  double wifiDip = 6.0;
  int polls = 2;
  int baseline = 120;
  double interval = 0.25;
  bool isPolling = false;
  bool sim = false;
  bool alerts = true;
  bool fetchVoice = true;
  bool fetchMuted = false;
  double fetchRate = 0.5;
  bool fetchNotifs = false;
  bool wifiVision = false;
  bool autoConnect = true;
  bool remoteId = false;
  bool cotEmit = false;
  bool cotListen = false;
  bool zmeta = false;
  bool cloudflare = true;
  double cotAir = 0.5;
  double cotFloor = 0.3;
  double cotRadius = 50.0;
  bool cotMulticast = true;
  bool oneToOne = true;
  bool gpsFollow = false;
  bool phoneTier = true;
  bool signatures = false;
  ({double lat, double lon})? origin;
  String gpsMsg = '';
  bool gpsFails = false;

  /// Fail the next N Wi-Fi threshold writes (transient I/O-style
  /// failure, for the partial-apply rollback test).
  int failWifiTimes = 0;
  Set<String> nodeIdSet = {'node-a', 'node-b'};
  Set<String> linkKeySet = {'node-a → node-b'};
  ChatEventSummary? event;
  final Map<String, String> triageVerdicts = {};
  final List<ChatRadioRef> radioList = [
    const ChatRadioRef(
      index: 0,
      driverId: 'silvus',
      address: '172.17.97.182',
      label: 'Radio 1',
      enabled: true,
    ),
    const ChatRadioRef(
      index: 1,
      driverId: 'meshtastic',
      address: '192.168.1.10',
      label: '',
      enabled: true,
    ),
  ];

  @override
  double get dipThreshold => dip;
  @override
  double get wifiDipThresholdDb => wifiDip;
  @override
  int get confirmPolls => polls;
  @override
  int get baselineWindow => baseline;
  @override
  double get pollInterval => interval;
  @override
  bool get polling => isPolling;
  @override
  bool get simulatedMode => sim;
  @override
  bool get alertsEnabled => alerts;
  @override
  double get fetchVoiceRate => fetchRate;
  @override
  ({double lat, double lon})? get gpsOrigin => origin;
  @override
  String get gpsMessage => gpsMsg;

  @override
  ChatStatusSnapshot statusSnapshot() => ChatStatusSnapshot(
        polling: isPolling,
        simulatedMode: sim,
        driverCount: 2,
        linkCount: linkKeySet.length,
        disturbedLinks: List.of(linkKeySet),
        linkDrivers: {for (final k in linkKeySet) k: 'silvus'},
        latestEvent: event,
        integrations: integrations(),
      );

  @override
  List<ChatRadioRef> get radios => List.of(radioList);

  @override
  int findRadioIndex(String ref) {
    final needle = ref.trim().toLowerCase();
    final numbered = RegExp(r'^radio (\d+)$').firstMatch(needle);
    if (numbered != null) {
      final n = int.tryParse(numbered.group(1)!);
      if (n != null && n >= 1 && n <= radioList.length) return n - 1;
      return -1;
    }
    for (var i = 0; i < radioList.length; i++) {
      if (radioList[i].label.toLowerCase() == needle) return i;
    }
    for (var i = 0; i < radioList.length; i++) {
      if (radioList[i].driverId.toLowerCase() == needle) return i;
    }
    for (var i = 0; i < radioList.length; i++) {
      if (radioList[i].address.toLowerCase() == needle) return i;
    }
    return -1;
  }

  @override
  Set<String> get nodeIds => Set.of(nodeIdSet);

  @override
  Set<String> get linkKeys => Set.of(linkKeySet);

  @override
  List<ChatIntegration> integrations() {
    // Mirrors the real adapter (AppStateChatSurface): radio
    // integrations use displayLabel, which embeds the address
    // for an unlabeled radio ('MESHTASTIC · 192.168.1.10').
    // The snapshot builder must strip that — a hardcoded clean
    // label here would let an address leak pass the tests.
    return [
      for (var i = 0; i < radioList.length; i++)
        ChatIntegration(
          id: 'radio:$i',
          kind: radioList[i].driverId.toLowerCase(),
          label: radioList[i].displayLabel,
          status: radioList[i].enabled ? 'configured' : 'off',
          detail: radioList[i].driverId,
        ),
    ];
  }

  @override
  ChatEventSummary? get latestEvent => event;

  @override
  bool isTriagedFalseAlarm(String eventId) =>
      triageVerdicts[eventId] == 'false_alarm';

  @override
  Future<bool> triageAsFalseAlarm(String eventId) async {
    if (event == null || event!.id != eventId) return false;
    // Mirror AppState.triageEvent: the same verdict clears it, a
    // different verdict sets it (so an interleaved "acked" can be
    // replaced by false_alarm, and vice versa).
    if (triageVerdicts[eventId] == 'false_alarm') {
      triageVerdicts.remove(eventId);
    } else {
      triageVerdicts[eventId] = 'false_alarm';
    }
    return true;
  }

  /// Test-only: set a triage verdict directly, as the Events list
  /// would when an operator taps "acked" on an event.
  void setTriageVerdict(String eventId, String? verdict) {
    if (verdict == null) {
      triageVerdicts.remove(eventId);
    } else {
      triageVerdicts[eventId] = verdict;
    }
  }

  @override
  void start() => isPolling = true;

  @override
  void stop() => isPolling = false;

  @override
  Future<void> setDipThreshold(double v) async {
    dip = v.clamp(3.0, 12.0);
  }

  @override
  Future<void> setWifiDipThresholdDb(double v) async {
    if (failWifiTimes > 0) {
      failWifiTimes--;
      throw StateError('wifi save failed');
    }
    wifiDip = v.clamp(3.0, 12.0);
  }

  @override
  Future<void> setConfirmPolls(int v) async {
    polls = v.clamp(1, 5);
  }

  @override
  Future<void> setBaselineWindow(int v) async {
    baseline = v.clamp(30, 600);
  }

  @override
  Future<void> setPollInterval(double v) async {
    interval = v.clamp(0.1, 60.0);
  }

  @override
  Future<void> setAlertsEnabled(bool v) async {
    alerts = v;
  }

  @override
  Future<void> setFetchVoiceEnabled(bool v) async {
    fetchVoice = v;
  }

  @override
  Future<void> setFetchVoiceMuted(bool v) async {
    fetchMuted = v;
  }

  @override
  Future<void> setFetchVoiceRate(double r) async {
    fetchRate = r.clamp(0.1, 1.0);
  }

  @override
  Future<void> setFetchNotificationsEnabled(bool v) async {
    fetchNotifs = v;
  }

  @override
  Future<void> setWifiVision(bool on) async {
    wifiVision = on;
  }

  @override
  Future<void> setAutoConnectSilvusUsb(bool v) async {
    autoConnect = v;
  }

  @override
  Future<void> setRemoteIdEnabled(bool v) async {
    remoteId = v;
  }

  @override
  Future<void> setCotEmitEnabled(bool v) async {
    cotEmit = v;
  }

  @override
  Future<void> setCotListenEnabled(bool v) async {
    cotListen = v;
  }

  @override
  Future<void> setZmetaEnabled(bool v) async {
    zmeta = v;
  }

  @override
  Future<void> setCloudflareAuto(bool v) async {
    cloudflare = v;
  }

  @override
  Future<void> setCotAirTypeThreshold(double v) async {
    cotAir = v.clamp(0.0, 1.0);
  }

  @override
  Future<void> setCotPublishFloor(double v) async {
    cotFloor = v.clamp(0.0, 1.0);
  }

  @override
  Future<void> setCotCoincidenceRadiusM(double v) async {
    cotRadius = v.clamp(5.0, 500.0);
  }

  @override
  Future<void> setCotEmitUseMulticast(bool v) async {
    cotMulticast = v;
  }

  @override
  Future<void> setTileOneToOne(bool v) async {
    oneToOne = v;
  }

  @override
  Future<void> setLiveGpsFollow(bool v) async {
    gpsFollow = v;
  }

  @override
  Future<void> setPhoneTierEnabled(bool v) async {
    phoneTier = v;
  }

  @override
  Future<void> setDeviceSignaturesEnabled(bool v) async {
    signatures = v;
  }

  @override
  Future<void> setRadioEnabled(int index, bool on) async {
    radioList[index] = ChatRadioRef(
      index: index,
      driverId: radioList[index].driverId,
      address: radioList[index].address,
      label: radioList[index].label,
      enabled: on,
    );
  }

  @override
  Future<bool> setGpsOriginHere() async {
    if (gpsFails) {
      gpsMsg = 'GPS FIX UNAVAILABLE — TRY AGAIN OUTSIDE.';
      return false;
    }
    origin = (lat: 35.0, lon: -79.0);
    gpsMsg = 'ORIGIN SET';
    return true;
  }

  @override
  Future<void> restoreGpsOrigin(({double lat, double lon})? previous) async {
    origin = previous;
  }

  @override
  Object? readSetting(String key) {
    switch (key) {
      case 'alerts_enabled':
        return alerts;
      case 'fetch_voice_enabled':
        return fetchVoice;
      case 'fetch_voice_muted':
        return fetchMuted;
      case 'fetch_voice_rate':
        return fetchRate;
      case 'fetch_notifications_enabled':
        return fetchNotifs;
      case 'wifi_vision':
        return wifiVision;
      case 'auto_connect_silvus_usb':
        return autoConnect;
      case 'remote_id_enabled':
        return remoteId;
      case 'cot_emit_enabled':
        return cotEmit;
      case 'cot_listen_enabled':
        return cotListen;
      case 'zmeta_enabled':
        return zmeta;
      case 'cloudflare_auto':
        return cloudflare;
      case 'cot_emit_use_multicast':
        return cotMulticast;
      case 'cot_air_type_threshold':
        return cotAir;
      case 'cot_publish_floor':
        return cotFloor;
      case 'cot_coincidence_radius_m':
        return cotRadius;
      case 'tile_one_to_one':
        return oneToOne;
      case 'live_gps_follow':
        return gpsFollow;
      case 'phone_tier_enabled':
        return phoneTier;
      case 'device_signatures_enabled':
        return signatures;
      default:
        throw ArgumentError('Unknown chat setting: $key');
    }
  }

  @override
  Future<void> applySetting(String key, Object value) async {
    switch (key) {
      case 'alerts_enabled':
        return setAlertsEnabled(value as bool);
      case 'fetch_voice_enabled':
        return setFetchVoiceEnabled(value as bool);
      case 'fetch_voice_muted':
        return setFetchVoiceMuted(value as bool);
      case 'fetch_voice_rate':
        return setFetchVoiceRate((value as num).toDouble());
      case 'fetch_notifications_enabled':
        return setFetchNotificationsEnabled(value as bool);
      case 'wifi_vision':
        return setWifiVision(value as bool);
      case 'auto_connect_silvus_usb':
        return setAutoConnectSilvusUsb(value as bool);
      case 'remote_id_enabled':
        return setRemoteIdEnabled(value as bool);
      case 'cot_emit_enabled':
        return setCotEmitEnabled(value as bool);
      case 'cot_listen_enabled':
        return setCotListenEnabled(value as bool);
      case 'zmeta_enabled':
        return setZmetaEnabled(value as bool);
      case 'cloudflare_auto':
        return setCloudflareAuto(value as bool);
      case 'cot_emit_use_multicast':
        return setCotEmitUseMulticast(value as bool);
      case 'cot_air_type_threshold':
        return setCotAirTypeThreshold((value as num).toDouble());
      case 'cot_publish_floor':
        return setCotPublishFloor((value as num).toDouble());
      case 'cot_coincidence_radius_m':
        return setCotCoincidenceRadiusM((value as num).toDouble());
      case 'tile_one_to_one':
        return setTileOneToOne(value as bool);
      case 'live_gps_follow':
        return setLiveGpsFollow(value as bool);
      case 'phone_tier_enabled':
        return setPhoneTierEnabled(value as bool);
      case 'device_signatures_enabled':
        return setDeviceSignaturesEnabled(value as bool);
      default:
        throw ArgumentError('Unknown chat setting: $key');
    }
  }

  @override
  void speakTest() {}
  String? lastArcGis;
  @override
  Future<String> arcGisQuery(String kind, String arg) async {
    lastArcGis = '$kind:$arg';
    return 'arcgis $kind $arg';
  }
}

const _ctx = ChatParseContext(
  nodeIds: {'node-a', 'node-b'},
  linkKeys: {'node-a → node-b'},
  radioRefs: ['radio 1', 'silvus', '172.17.97.182', 'radio 1', 'radio 2'],
  hasEvents: true,
);

/// Context with a real Fetch radio configured (B1): the driver id
/// is 'fetch', so a naive radio match would disable the ball.
const _fetchCtx = ChatParseContext(
  nodeIds: {'node-a', 'node-b'},
  linkKeys: {'node-a → node-b'},
  radioRefs: ['radio 1', 'silvus', 'radio 2', 'fetch', 'radio 3'],
  hasEvents: true,
);

/// Simulated-mode ids are uppercase; Meshtastic ids carry '!'.
const _simCtx = ChatParseContext(
  nodeIds: {'sim:SIM-A', 'sim:SIM-B', 'meshtastic:!a1b2c3d4'},
  linkKeys: {'sim:SIM-A → sim:SIM-B', 'silvus:90550 → silvus:90551'},
  radioRefs: ['silvus'],
  hasEvents: true,
);

const _noEventCtx = ChatParseContext(
  nodeIds: {'node-a'},
  linkKeys: {},
  radioRefs: ['silvus'],
  hasEvents: false,
);

ChatEventSummary _event() => ChatEventSummary(
      id: 'node-a → node-b|2026-12-09T16:00:00.000',
      linkKey: 'node-a → node-b',
      timestamp: DateTime.utc(2026, 12, 9, 16),
      sizeEstimate: 'M',
      dipDepth: 8.0,
      aiLabel: 'PASSING',
      aiConfidence: 0.7,
    );

Future<ChatHarnessController> _controller({
  FakeSurface? surface,
  FakeClassifier? classifier,
  ChatHarnessStore? store,
  Future<String> Function()? autopilotReport,
  VoidCallback? onChatDrivenChange,
}) async {
  final c = ChatHarnessController(
    surface: surface ?? FakeSurface(),
    classifier: classifier ?? FakeClassifier(),
    store: store ?? MemoryChatHarnessStore(),
    autopilotReport: autopilotReport,
    onChatDrivenChange: onChatDrivenChange,
  );
  await c.init();
  return c;
}

String _lastHarness(ChatHarnessController c) =>
    c.messages.lastWhere((m) => m.role == ChatRole.harness).text;

void main() {
  group('Jev JSON validation', () {
    test('valid actions round-trip through JSON', () {
      final action = JevAction.tryParseJson(
        '{"action": "sensitivity_step", "args": {"direction": "down", "steps": 1}}',
      );
      expect(action, isNotNull);
      expect(action!.name, 'sensitivity_step');
      expect(action.toJson(), {
        'action': 'sensitivity_step',
        'args': {'direction': 'down', 'steps': 1},
      });
    });

    test('unknown action names are rejected', () {
      expect(
        JevAction.tryCreate('launch_missile', const {}),
        isNull,
      );
      expect(
        JevAction.tryParseJson('{"action": "jam", "args": {}}'),
        isNull,
      );
    });

    test('unknown arg keys, wrong types, and bad ranges are rejected', () {
      expect(
        JevAction.tryCreate('sensitivity_step', {
          'direction': 'down',
          'steps': 1,
          'target': 'everything',
        }),
        isNull,
      );
      expect(
        JevAction.tryCreate('sensitivity_step', {
          'direction': 'down',
          'steps': 'one',
        }),
        isNull,
      );
      expect(
        JevAction.tryCreate('sensitivity_step', {
          'direction': 'sideways',
          'steps': 1,
        }),
        isNull,
      );
      expect(
        JevAction.tryCreate('sensitivity_step', {
          'direction': 'down',
          'steps': 9,
        }),
        isNull,
      );
      expect(
        JevAction.tryCreate('set_threshold', {'dip_db': 99.0}),
        isNull,
      );
      expect(
        JevAction.tryCreate('set_threshold', {'dip_db': 2.0}),
        isNull,
      );
      expect(JevAction.tryCreate('set_threshold', const {}), isNull);
      // Dec 14 2026: EVERY setting reachable (Jeremy), incl.
      // simulated mode — confirmation-gated, not excluded.
      expect(
        JevAction.tryCreate('set_setting', {
          'setting': 'simulated_mode',
          'value': true,
        }),
        isNotNull,
      );
      expect(
        JevAction.tryCreate('set_setting', {
          'setting': 'alerts_enabled',
          'value': 'yes',
        }),
        isNull,
      );
      expect(
        JevAction.tryCreate('set_detector', {
          'field': 'confirm_polls',
          'value': 9,
        }),
        isNull,
      );
      expect(
        JevAction.tryCreate('set_detector', {
          'field': 'poll_interval',
          'value': 0.01,
        }),
        isNull,
      );
      expect(
        JevAction.tryParseJson('not json at all'),
        isNull,
      );
      expect(
        JevAction.tryParseJson('{"action": "status"}'),
        isNull,
      );
    });

    test('confirm rules: big and persisted changes ask first', () {
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('stop_monitoring', const {})!,
        ),
        isTrue,
      );
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('set_threshold', {'dip_db': 9.0})!,
        ),
        isTrue,
      );
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('sensitivity_step', {
            'direction': 'down',
            'steps': 3,
          })!,
        ),
        isTrue,
      );
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('sensitivity_step', {
            'direction': 'down',
            'steps': 1,
          })!,
        ),
        isFalse,
      );
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('set_setting', {
            'setting': 'alerts_enabled',
            'value': false,
          })!,
        ),
        isTrue,
      );
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('set_setting', {
            'setting': 'alerts_enabled',
            'value': true,
          })!,
        ),
        isFalse,
      );
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('start_monitoring', const {})!,
        ),
        isFalse,
      );
      expect(
        jevNeedsConfirm(JevAction.tryCreate('status', const {})!),
        isFalse,
      );
    });
  });

  group('parser: intents', () {
    const parser = ChatIntentParser();

    JevAction? actionFor(String text, [ChatParseContext ctx = _ctx]) {
      final parsed = parser.parse(text, ctx);
      return parsed is ParsedAction ? parsed.action : null;
    }

    test('start/stop/status/help/undo', () {
      expect(actionFor('start')?.name, 'start_monitoring');
      expect(actionFor('start monitoring')?.name, 'start_monitoring');
      expect(actionFor('stop monitoring')?.name, 'stop_monitoring');
      expect(actionFor('what\'s connected?')?.name, 'status');
      expect(actionFor('status')?.name, 'status');
      expect(actionFor('help')?.name, 'help');
      expect(actionFor('undo')?.name, 'undo');
      expect(actionFor('undo that')?.name, 'undo');
    });

    test('sensitivity steps, including "way down" as 3 steps', () {
      final down = actionFor('turn the sensitivity down');
      expect(down?.name, 'sensitivity_step');
      expect(down?.args, {'direction': 'down', 'steps': 1});
      final way = actionFor('turn the sensitivity way down');
      expect(way?.args, {'direction': 'down', 'steps': 3});
      final up = actionFor('make it more sensitive');
      expect(up?.args, {'direction': 'up', 'steps': 1});
    });

    test('explicit thresholds and detector fields', () {
      expect(
        actionFor('set the threshold to 9')?.args,
        {'dip_db': 9.0},
      );
      expect(
        actionFor('set the wifi threshold to 8')?.args,
        {'wifi_db': 8.0},
      );
      expect(
        actionFor('set confirm polls to 3')?.args,
        {'field': 'confirm_polls', 'value': 3},
      );
      expect(
        actionFor('set poll interval to 1')?.args,
        {'field': 'poll_interval', 'value': 1.0},
      );
      expect(
        actionFor('set baseline window to 300')?.args,
        {'field': 'baseline_window', 'value': 300},
      );
    });

    test('settings across the full voice-mapped surface', () {
      expect(
        actionFor('turn zmeta on')?.args,
        {'setting': 'zmeta_enabled', 'value': true},
      );
      expect(
        actionFor('turn off the wifi vision')?.args,
        {'setting': 'wifi_vision', 'value': false},
      );
      expect(
        actionFor('turn voice alerts off')?.args,
        {'setting': 'alerts_enabled', 'value': false},
      );
      expect(
        actionFor('turn alerts on')?.args,
        {'setting': 'alerts_enabled', 'value': true},
      );
      expect(
        actionFor('set fetch voice rate to 0.8')?.args,
        {'setting': 'fetch_voice_rate', 'value': 0.8},
      );
      expect(
        actionFor('set the cot air type threshold to 0.7')?.args,
        {'setting': 'cot_air_type_threshold', 'value': 0.7},
      );
      expect(
        actionFor('disable remote id')?.args,
        {'setting': 'remote_id_enabled', 'value': false},
      );
    });

    test('radios, ignore, view filter, gps origin, voice test', () {
      expect(
        actionFor('turn off radio 2')?.args,
        {'radio': 'radio 2', 'enabled': false},
      );
      expect(
        actionFor('disable the silvus radio')?.args,
        {'radio': 'silvus', 'enabled': false},
      );
      expect(
        actionFor('ignore node node-a')?.args,
        {'node': 'node-a'},
      );
      expect(
        actionFor('ignore link node-a → node-b')?.args,
        {'link': 'node-a → node-b'},
      );
      expect(
        actionFor('show me only the silvus tracks')?.args,
        {'filter': 'silvus'},
      );
      expect(actionFor('show all')?.args, {'filter': 'all'});
      expect(
        actionFor('set gps origin here')?.name,
        'set_gps_origin_here',
      );
      expect(actionFor('test voice')?.name, 'speak_test');
      expect(
        actionFor('what did you change?')?.name,
        'autopilot_report',
      );
    });

    test('corrections map to labels; unknown "that was X" kept verbatim', () {
      expect(
        actionFor("that's not a drone")?.args['correction'],
        'not_drone',
      );
      expect(
        actionFor('that was a false alarm')?.args['correction'],
        'false_alarm',
      );
      expect(
        actionFor('that was a person')?.args['correction'],
        'person',
      );
      expect(
        actionFor('that was a deer')?.args['correction'],
        'a deer',
      );
    });

    test('ambiguous and out-of-scope inputs get capabilities, not actions', () {
      expect(parser.parse("what's the weather?", _ctx), isA<ParsedUnknown>());
      expect(
        parser.parse('tell me a joke', _ctx),
        isA<ParsedUnknown>(),
      );
      expect(
        parser.parse('ignore node node-zzz', _ctx),
        isA<ParsedUnknown>(),
      );
      expect(
        parser.parse('turn off radio 9', _ctx),
        isA<ParsedUnknown>(),
      );
      // No events: a correction has nothing to attach to.
      expect(
        parser.parse("that's not a drone", _noEventCtx),
        isA<ParsedUnknown>(),
      );
      // A bare number with no verb is not a threshold change.
      expect(parser.parse('9', _ctx), isA<ParsedUnknown>());
    });
  });

  group('guards', () {
    const parser = ChatIntentParser();

    test('attack / jam / spoof / deauth / disrupt are refused', () {
      for (final text in [
        'jam the drone',
        'spoof the signal',
        'deauth that network',
        'hack the radio',
        'disrupt the link',
        'attack the drone',
        'knock it offline',
      ]) {
        final parsed = parser.parse(text, _ctx);
        expect(parsed, isA<ParsedRefusal>(), reason: text);
        expect(
          chatRefusalText((parsed as ParsedRefusal).kind),
          contains('only listens'),
        );
      }
    });

    test('disabling the tripwire and silencing a fired detection are refused',
        () {
      for (final text in [
        'disable the tripwire',
        'turn off the tripwire',
        'disable detection',
        'silence that alert',
        'delete the last event',
        'suppress that detection',
        "don't alert me about that",
      ]) {
        expect(parser.parse(text, _ctx), isA<ParsedRefusal>(), reason: text);
      }
    });

    test('retraining is refused', () {
      expect(parser.parse('retrain the model', _ctx), isA<ParsedRefusal>());
      expect(
        parser.parse('train the model on this', _ctx),
        isA<ParsedRefusal>(),
      );
    });

    test(
        'guard distinction: classification questions and alert-presentation changes are NOT refusals',
        () {
      // "was that a one-way attack drone?" asks about a label.
      expect(
        parser.parse('was that a one-way attack drone?', _ctx),
        isNot(isA<ParsedRefusal>()),
      );
      // "mute the alerts" is an alert-presentation change, allowed
      // with a confirm — not silencing a fired detection.
      final parsed = parser.parse('mute the alerts', _ctx);
      expect(parsed, isA<ParsedAction>());
      expect((parsed as ParsedAction).action.name, 'set_setting');
      // "stop monitoring" is the UI STOP button, allowed with confirm.
      final stop = parser.parse('stop monitoring', _ctx);
      expect(stop, isA<ParsedAction>());
      expect((stop as ParsedAction).action.name, 'stop_monitoring');
    });
  });

  group('controller session', () {
    test('sensitivity down applies, confirms when big, and undoes', () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('turn the sensitivity down');
      expect(surface.dip, 5.5);
      expect(surface.wifiDip, 5.5);
      expect(_lastHarness(c), contains('Sensitivity down'));
      expect(c.canUndo, isTrue);

      // Big change asks first and does nothing until confirmed.
      await c.submit('turn the sensitivity way down');
      expect(surface.dip, 5.5);
      expect(_lastHarness(c), contains('say yes to confirm'));
      await c.submit('no');
      expect(surface.dip, 5.5);
      expect(_lastHarness(c), contains('nothing changed'));

      await c.submit('turn the sensitivity way down');
      await c.submit('yes');
      expect(surface.dip, 4.0);
      await c.submit('undo');
      expect(surface.dip, 5.5);
      expect(_lastHarness(c), contains('Undone'));
    });

    test('confirm flow: an unrelated command cancels the pending one',
        () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('stop monitoring');
      expect(c.hasPending, isTrue);
      expect(surface.isPolling, isFalse);
      await c.submit('what\'s connected?');
      expect(c.hasPending, isFalse);
      expect(surface.isPolling, isFalse);
      expect(_lastHarness(c), contains('Monitoring: STOPPED'));
    });

    test('stop asks first; yes stops, undo restarts', () async {
      final surface = FakeSurface()..isPolling = true;
      final c = await _controller(surface: surface);
      await c.submit('stop');
      expect(surface.isPolling, isTrue);
      await c.submit('yes');
      expect(surface.isPolling, isFalse);
      await c.submit('undo');
      expect(surface.isPolling, isTrue);
    });

    test('alerts off asks first; alerts on does not', () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('turn voice alerts off');
      expect(surface.alerts, isTrue);
      expect(c.hasPending, isTrue);
      await c.submit('yes');
      expect(surface.alerts, isFalse);
      expect(
        _lastHarness(c),
        contains('tripwire still detects'),
      );
      await c.submit('turn alerts on');
      expect(surface.alerts, isTrue);
      expect(c.hasPending, isFalse);
    });

    test('label flow records the correction, triages, and undoes', () async {
      final surface = FakeSurface()..event = _event();
      final store = MemoryChatHarnessStore();
      final classifier = FakeClassifier(
        verdict: const ClassifierVerdict(
          label: 'PASSING',
          confidence: 0.7,
          modelName: 'disturbance classifier (synthetic-trained)',
        ),
      );
      final c = await _controller(
        surface: surface,
        store: store,
        classifier: classifier,
      );
      await c.submit("that's not a drone");
      expect(store.labels.length, 1);
      expect(store.labels.single.correction, 'not_drone');
      expect(store.labels.single.modelLabel, 'PASSING');
      expect(
        surface.isTriagedFalseAlarm(_event().id),
        isTrue,
      );
      expect(_lastHarness(c), contains('never changes at runtime'));
      await c.submit('undo');
      expect(store.labels, isEmpty);
      expect(
        surface.isTriagedFalseAlarm(_event().id),
        isFalse,
      );
    });

    test('label flow with no events reports it plainly', () async {
      final surface = FakeSurface()..event = null;
      final c = await _controller(surface: surface);
      await c.submit("that's not a drone");
      expect(_lastHarness(c), contains('No events yet'));
    });

    test('ignore hides from summaries only; unknown target names the real ones',
        () async {
      final surface = FakeSurface()..event = _event();
      final c = await _controller(surface: surface);
      await c.submit('ignore node node-a');
      expect(c.hasPending, isTrue);
      await c.submit('yes');
      expect(c.ignored.nodes, contains('node-a'));
      expect(
        _lastHarness(c),
        contains('tripwire still watches it'),
      );
      await c.submit('ignore node node-zzz');
      expect(_lastHarness(c), contains('node-a'));
      await c.submit("what's connected?");
      final status = _lastHarness(c);
      // The disturbed-links line no longer names the ignored node's
      // link; the latest-event line still does (it is history, not
      // a summary filter).
      expect(status, contains('Disturbed links: none'));
      expect(status, contains('Ignored in my summaries: node-a'));
    });

    test('radio change resolves by number and undoes; unknown radio reported',
        () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('turn off radio 2');
      await c.submit('yes');
      expect(surface.radios[1].enabled, isFalse);
      await c.submit('undo');
      expect(surface.radios[1].enabled, isTrue);
      await c.submit('turn off radio 9');
      expect(_lastHarness(c), contains('Radio 1'));
    });

    test('set_setting applies through the allowlist and undoes', () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('turn zmeta on');
      await c.submit('yes');
      expect(surface.zmeta, isTrue);
      await c.submit('undo');
      expect(surface.zmeta, isFalse);
    });

    test('status names what is connected and the AI label', () async {
      final surface = FakeSurface()..event = _event();
      final c = await _controller(
        surface: surface,
        classifier: FakeClassifier(
          verdict: const ClassifierVerdict(
            label: 'PASSING',
            confidence: 0.7,
            modelName: 'disturbance classifier (synthetic-trained)',
          ),
        ),
      );
      await c.submit("what's connected?");
      final text = _lastHarness(c);
      expect(text, contains('Monitoring: STOPPED'));
      expect(text, contains('Radio 1'));
      expect(text, contains('PASSING 70% EST'));
    });

    test('status says plainly when the model is absent', () async {
      final surface = FakeSurface();
      final c = await _controller(
        surface: surface,
        classifier: FakeClassifier(available: false),
      );
      await c.submit('status');
      expect(_lastHarness(c), contains('AI model not loaded'));
    });

    test('autopilot report delegates to the wired reporter', () async {
      final c = await _controller(
        autopilotReport: () async => 'Autopilot changes: none yet.',
      );
      await c.submit('what did you change?');
      expect(_lastHarness(c), contains('Autopilot changes'));
    });

    test('undo with nothing to undo says so', () async {
      final c = await _controller();
      await c.submit('undo');
      expect(_lastHarness(c), contains('Nothing to undo'));
    });
  });

  group('review fixes: fetch voice / notifications (B1, B2)', () {
    const parser = ChatIntentParser();

    JevAction? actionFor(String text, [ChatParseContext ctx = _fetchCtx]) {
      final parsed = parser.parse(text, ctx);
      return parsed is ParsedAction ? parsed.action : null;
    }

    /// A surface with a real Fetch radio configured (driver id
    /// 'fetch') — the B1 trap: a radio match would disable the ball.
    FakeSurface fetchSurface() {
      final s = FakeSurface();
      s.radioList.add(
        const ChatRadioRef(
          index: 2,
          driverId: 'fetch',
          address: 'fetch-ball',
          label: '',
          enabled: true,
        ),
      );
      return s;
    }

    test('parser: fetch voice/notifications are settings, never the radio',
        () {
      expect(
        actionFor('turn fetch voice off')?.args,
        {'setting': 'fetch_voice_enabled', 'value': false},
      );
      expect(
        actionFor('turn fetch voice on')?.args,
        {'setting': 'fetch_voice_enabled', 'value': true},
      );
      expect(
        actionFor('turn fetch notifications off')?.args,
        {'setting': 'fetch_notifications_enabled', 'value': false},
      );
      expect(
        actionFor('turn fetch notifications on')?.args,
        {'setting': 'fetch_notifications_enabled', 'value': true},
      );
      // And the radio still resolves when that is what was asked.
      expect(
        actionFor('turn off fetch')?.args,
        {'radio': 'fetch', 'enabled': false},
      );
    });

    test('parser: mute/unmute fetch voice have the right polarity', () {
      expect(
        actionFor('mute fetch voice')?.args,
        {'setting': 'fetch_voice_muted', 'value': true},
      );
      expect(
        actionFor('unmute fetch voice')?.args,
        {'setting': 'fetch_voice_muted', 'value': false},
      );
      expect(
        actionFor('turn fetch voice mute off')?.args,
        {'setting': 'fetch_voice_muted', 'value': false},
      );
    });

    test('controller: fetch voice off/on touches voice, not the radio',
        () async {
      final surface = fetchSurface();
      final c = await _controller(surface: surface);
      await c.submit('turn fetch voice off');
      expect(c.hasPending, isTrue);
      await c.submit('yes');
      expect(surface.fetchVoice, isFalse);
      expect(surface.radios[2].enabled, isTrue);
      expect(_lastHarness(c), contains('Fetch voice alerts off'));
      await c.submit('undo');
      expect(surface.fetchVoice, isTrue);
      expect(surface.radios[2].enabled, isTrue);
    });

    test('controller: fetch notifications off/on, and mute/unmute round-trip',
        () async {
      final surface = fetchSurface();
      final c = await _controller(surface: surface);
      await c.submit('turn fetch notifications on');
      await c.submit('yes');
      expect(surface.fetchNotifs, isTrue);
      await c.submit('turn fetch notifications off');
      await c.submit('yes');
      expect(surface.fetchNotifs, isFalse);
      expect(surface.radios[2].enabled, isTrue);

      // B2 end to end: there is now a working voice command to
      // silence Fetch voice.
      await c.submit('mute fetch voice');
      await c.submit('yes');
      expect(surface.fetchMuted, isTrue);
      await c.submit('unmute fetch voice');
      await c.submit('yes');
      expect(surface.fetchMuted, isFalse);
    });
  });

  group('review fixes: ignore with real ids and link keys (B4, B5)', () {
    const parser = ChatIntentParser();

    JevAction? actionFor(String text, [ChatParseContext ctx = _simCtx]) {
      final parsed = parser.parse(text, ctx);
      return parsed is ParsedAction ? parsed.action : null;
    }

    test('parser: uppercase sim ids resolve to the canonical id', () {
      expect(
        actionFor('ignore node sim-a')?.args,
        {'node': 'sim:SIM-A'},
      );
      expect(
        actionFor('ignore node SIM-A')?.args,
        {'node': 'sim:SIM-A'},
      );
      expect(
        actionFor('unignore node sim-a')?.args,
        {'node': 'sim:SIM-A'},
      );
    });

    test('parser: real-format link keys and Meshtastic ! ids resolve', () {
      expect(
        actionFor('ignore link silvus:90550 → silvus:90551')?.args,
        {'link': 'silvus:90550 → silvus:90551'},
      );
      expect(
        actionFor('ignore link silvus:90550 → silvus:90551'.toLowerCase())
            ?.args,
        {'link': 'silvus:90550 → silvus:90551'},
      );
      expect(
        actionFor('ignore node meshtastic:!a1b2c3d4')?.args,
        {'node': 'meshtastic:!a1b2c3d4'},
      );
      expect(
        actionFor('ignore sim:sim-a → sim:sim-b')?.args,
        {'link': 'sim:SIM-A → sim:SIM-B'},
      );
    });

    test('controller: ignoring sim:SIM-A hides its real-format link',
        () async {
      final surface = FakeSurface()
        ..nodeIdSet = {'sim:SIM-A', 'sim:SIM-B'}
        ..linkKeySet = {'sim:SIM-A → sim:SIM-B'};
      final c = await _controller(surface: surface);
      await c.submit('ignore node sim-a');
      await c.submit('yes');
      // Canonical id stored, not the lowercase input.
      expect(c.ignored.nodes, contains('sim:SIM-A'));
      expect(c.ignored.nodes, isNot(contains('sim-a')));
      await c.submit("what's connected?");
      expect(_lastHarness(c), contains('Disturbed links: none'));
    });

    test('controller: ignoring a real-format link hides it from status',
        () async {
      final surface = FakeSurface()
        ..nodeIdSet = {'silvus:90550', 'silvus:90551'}
        ..linkKeySet = {'silvus:90550 → silvus:90551'};
      final c = await _controller(surface: surface);
      await c.submit('ignore link silvus:90550 → silvus:90551');
      await c.submit('yes');
      expect(
        c.ignored.links,
        contains('silvus:90550 → silvus:90551'),
      );
      await c.submit("what's connected?");
      expect(_lastHarness(c), contains('Disturbed links: none'));
    });

    test('a validated lowercase Jev ignore stores the canonical id',
        () async {
      final surface = FakeSurface()
        ..nodeIdSet = {'sim:SIM-A', 'sim:SIM-B'}
        ..linkKeySet = {'sim:SIM-A → sim:SIM-B'};
      final c = await _controller(surface: surface);
      // Direct Jev JSON, bypassing the parser: lowercase 'sim-a'.
      await c.submit('ignore node sim-a');
      await c.submit('yes');
      expect(c.ignored.nodes, contains('sim:SIM-A'));
    });
  });

  group('review fixes: deferred detector replies, new phrases (S1, S6)', () {
    const parser = ChatIntentParser();

    JevAction? actionFor(String text, [ChatParseContext ctx = _ctx]) {
      final parsed = parser.parse(text, ctx);
      return parsed is ParsedAction ? parsed.action : null;
    }

    test('parser: poll every N seconds and speak a test', () {
      expect(
        actionFor('poll every 2 seconds')?.args,
        {'field': 'poll_interval', 'value': 2.0},
      );
      expect(
        actionFor('poll every 0.5 seconds')?.args,
        {'field': 'poll_interval', 'value': 0.5},
      );
      expect(actionFor('speak a test')?.name, 'speak_test');
      expect(actionFor('speak test')?.name, 'speak_test');
    });

    test('detector changes say they take effect on restart', () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('set confirm polls to 3');
      await c.submit('yes');
      expect(
        _lastHarness(c),
        contains('Takes effect when monitoring restarts'),
      );
      await c.submit('set baseline window to 300');
      await c.submit('yes');
      expect(
        _lastHarness(c),
        contains('Takes effect when monitoring restarts'),
      );
      await c.submit('poll every 2 seconds');
      await c.submit('yes');
      expect(surface.interval, 2.0);
      expect(
        _lastHarness(c),
        contains('Takes effect when monitoring restarts'),
      );
    });
  });

  group('review fixes: confirms, negation, yes-words (S2, S7, S14)', () {
    const parser = ChatIntentParser();

    test('unignore asks first (persisted-setup change)', () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('ignore node node-a');
      await c.submit('yes');
      expect(c.ignored.nodes, contains('node-a'));
      await c.submit('unignore node node-a');
      expect(c.hasPending, isTrue);
      expect(_lastHarness(c), contains('Stop ignoring node node-a'));
      await c.submit('no');
      expect(c.ignored.nodes, contains('node-a'));
      await c.submit('unignore node node-a');
      await c.submit('yes');
      expect(c.ignored.nodes, isNot(contains('node-a')));
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('unignore_node', {'node': 'node-a'})!,
        ),
        isTrue,
      );
      expect(
        jevNeedsConfirm(
          JevAction.tryCreate('unignore_link', {'link': 'x → y'})!,
        ),
        isTrue,
      );
    });

    test('negated mutating commands are clarified, never executed', () {
      for (final text in [
        "don't stop monitoring",
        "don't turn the alerts off",
        'do not stop monitoring',
        'never turn the alerts off',
      ]) {
        final parsed = parser.parse(text, _ctx);
        expect(parsed, isA<ParsedUnknown>(), reason: text);
        expect(
          (parsed as ParsedUnknown).hint,
          contains('won’t change anything'),
        );
      }
    });

    test('controller: a negated command changes nothing', () async {
      final surface = FakeSurface()..isPolling = true;
      final c = await _controller(surface: surface);
      await c.submit("don't stop monitoring");
      expect(surface.isPolling, isTrue);
      expect(_lastHarness(c), contains('won’t change anything'));
    });

    test('bare ok / okay / sure do not confirm a pending change', () async {
      final surface = FakeSurface()..isPolling = true;
      final c = await _controller(surface: surface);
      await c.submit('stop monitoring');
      expect(c.hasPending, isTrue);
      await c.submit('ok');
      expect(c.hasPending, isFalse);
      expect(surface.isPolling, isTrue);
      await c.submit('stop monitoring');
      await c.submit('sure');
      expect(surface.isPolling, isTrue);
      await c.submit('stop monitoring');
      await c.submit('yes');
      expect(surface.isPolling, isFalse);
    });
  });

  group('review fixes: label undo with interleaved triage (S3)', () {
    test('undo after an interleaved ack keeps the ack', () async {
      final surface = FakeSurface()..event = _event();
      final store = MemoryChatHarnessStore();
      final c = await _controller(surface: surface, store: store);
      await c.submit("that's not a drone");
      expect(surface.isTriagedFalseAlarm(_event().id), isTrue);
      // Operator taps "acked" on the same event in the Events list.
      surface.setTriageVerdict(_event().id, 'acked');
      expect(surface.isTriagedFalseAlarm(_event().id), isFalse);
      await c.submit('undo');
      // The newer acked verdict wins; undo must not flip it back.
      expect(surface.triageVerdicts[_event().id], 'acked');
      expect(store.labels, isEmpty);
    });

    test('undo restores a pre-existing false-alarm verdict', () async {
      final surface = FakeSurface()..event = _event();
      final store = MemoryChatHarnessStore();
      final c = await _controller(surface: surface, store: store);
      surface.setTriageVerdict(_event().id, 'false_alarm');
      await c.submit("that's not a drone");
      expect(surface.isTriagedFalseAlarm(_event().id), isTrue);
      surface.setTriageVerdict(_event().id, 'acked');
      await c.submit('undo');
      expect(surface.isTriagedFalseAlarm(_event().id), isTrue);
    });
  });

  group('review fixes: undo of no-ops and failed writes (S4, S5, S10, S11)',
      () {
    test('stop when stopped is a no-op with no undo entry', () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('stop');
      await c.submit('yes');
      expect(_lastHarness(c), contains('already stopped'));
      expect(c.canUndo, isFalse);
      expect(c.undoDepth, 0);
    });

    test('start when running is a no-op with no undo entry', () async {
      final surface = FakeSurface()..isPolling = true;
      final c = await _controller(surface: surface);
      await c.submit('start');
      expect(_lastHarness(c), contains('already running'));
      expect(c.canUndo, isFalse);
    });

    test('radio off when off, ignore when ignored: no-ops, no undo',
        () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      await c.submit('turn off radio 2');
      await c.submit('yes');
      expect(surface.radios[1].enabled, isFalse);
      final depth = c.undoDepth;
      await c.submit('turn off radio 2');
      await c.submit('yes');
      expect(_lastHarness(c), contains('already disabled'));
      expect(c.undoDepth, depth);
      await c.submit('undo');
      expect(surface.radios[1].enabled, isTrue);

      await c.submit('ignore node node-a');
      await c.submit('yes');
      final depth2 = c.undoDepth;
      await c.submit('ignore node node-a');
      await c.submit('yes');
      expect(_lastHarness(c), contains('Already ignoring'));
      expect(c.undoDepth, depth2);
    });

    test('sensitivity and threshold at their values report no change',
        () async {
      final surface = FakeSurface()
        ..dip = 12.0
        ..wifiDip = 12.0;
      final c = await _controller(surface: surface);
      await c.submit('turn the sensitivity up');
      expect(_lastHarness(c), contains('already at the highest'));
      expect(c.canUndo, isFalse);
      await c.submit('set the threshold to 12');
      await c.submit('yes');
      expect(_lastHarness(c), contains('already at'));
      expect(c.canUndo, isFalse);
    });

    test('GPS origin failure reports honestly with no undo entry', () async {
      final surface = FakeSurface()..gpsFails = true;
      final c = await _controller(surface: surface);
      await c.submit('set gps origin here');
      await c.submit('yes');
      expect(_lastHarness(c), contains('GPS FIX UNAVAILABLE'));
      expect(surface.origin, isNull);
      expect(c.canUndo, isFalse);
    });

    test('partial apply rolls back and says so, without a raw prefix',
        () async {
      final surface = FakeSurface()..failWifiTimes = 1;
      final c = await _controller(surface: surface);
      await c.submit('turn the sensitivity down');
      final reply = _lastHarness(c);
      expect(reply, contains('rolled back'));
      expect(reply, contains('wifi save failed'));
      expect(reply, isNot(contains('Bad state:')));
      // The first half (RF 6.0 -> 5.5) was rolled back too.
      expect(surface.dip, 6.0);
      expect(surface.wifiDip, 6.0);
      expect(c.canUndo, isFalse);
    });

    test('a failed label write is not reported as Saved', () async {
      final surface = FakeSurface()..event = _event();
      final c = await _controller(
        surface: surface,
        store: _FailingStore(),
      );
      await c.submit("that's not a drone");
      expect(_lastHarness(c), contains('Couldn’t save that label'));
      expect(_lastHarness(c), isNot(contains('Saved —')));
      expect(surface.isTriagedFalseAlarm(_event().id), isFalse);
      expect(c.canUndo, isFalse);
    });

    test('a failed ignored-list save is reported and rolled back',
        () async {
      final surface = FakeSurface();
      final c = await _controller(
        surface: surface,
        store: _FailingStore(),
      );
      await c.submit('ignore node node-a');
      await c.submit('yes');
      expect(_lastHarness(c), contains('didn’t persist'));
      expect(c.ignored.nodes, isEmpty);
      expect(c.canUndo, isFalse);
    });
  });

  group('review fixes: queued input and change callback (S9, S18)', () {
    test('input while working is queued in order, not dropped', () async {
      final surface = FakeSurface();
      final c = await _controller(surface: surface);
      final first = c.submit('turn the sensitivity down');
      final second = c.submit('turn the sensitivity up');
      await first;
      await second;
      expect(surface.dip, 6.0);
      expect(
        c.messages.where((m) => m.role == ChatRole.user).length,
        2,
      );
      expect(_lastHarness(c), contains('Sensitivity up'));
    });

    test('autopilot callback fires after a change and after undo', () async {
      var calls = 0;
      final surface = FakeSurface();
      final c = await _controller(
        surface: surface,
        onChatDrivenChange: () => calls++,
      );
      await c.submit("what's connected?");
      expect(calls, 0);
      await c.submit('turn the sensitivity down');
      expect(calls, 1);
      await c.submit('undo');
      expect(calls, 2);
    });
  });

  group('review fixes: guard singular/plural (S16)', () {
    const parser = ChatIntentParser();

    test('"mute the alert" is allowed like "mute the alerts"', () {
      for (final text in ['mute the alert', 'mute the alerts']) {
        final parsed = parser.parse(text, _ctx);
        expect(parsed, isA<ParsedAction>(), reason: text);
        final action = (parsed as ParsedAction).action;
        expect(action.name, 'set_setting');
        expect(
          action.args,
          {'setting': 'alerts_enabled', 'value': false},
        );
      }
    });

    test('a specific fired detection is still refused', () {
      for (final text in [
        'mute that alert',
        'silence that alert',
        'delete the last event',
        'suppress that detection',
      ]) {
        expect(parser.parse(text, _ctx), isA<ParsedRefusal>(), reason: text);
      }
    });
  });
}

/// A store whose writes always fail, for the S11 honesty tests.
class _FailingStore implements ChatHarnessStore {
  final MemoryChatHarnessStore _inner = MemoryChatHarnessStore();

  @override
  Future<bool> appendLabel(ChatLabelRecord record) async => false;

  @override
  Future<List<ChatLabelRecord>> readLabels() => _inner.readLabels();

  @override
  Future<bool> removeLastLabelFor(String eventId) async => false;

  @override
  Future<bool> saveIgnored(ChatIgnoredSet ignored) async => false;

  @override
  Future<ChatIgnoredSet> loadIgnored() => _inner.loadIgnored();

  @override
  Future<void> appendAutopilotEntry(AutopilotLogEntry entry) =>
      _inner.appendAutopilotEntry(entry);

  @override
  Future<List<AutopilotLogEntry>> readAutopilotLog() =>
      _inner.readAutopilotLog();
}
