/// Adapters wiring the chat harness to the real [AppState].
///
/// The harness core only knows [ChatActionSurface] /
/// [ChatClassifierSource]; this file is the one place that knows
/// AppState. Every write here goes through the SAME setters and
/// methods the UI calls — there is no second control path.
///
/// Integration inventory (auto-pickup): assembled from the app's
/// OWN discovery/autoconnect state — [AppState.radioConfigs]
/// (validated candidates from DeviceAutoConnect watchers become
/// configs there), [AppState.driverStatuses] (live pollers), and
/// [AppState.phoneTier] (phone sources when no hardware is
/// attached). The harness never runs its own scan. When a radio is
/// plugged in and auto-connect validates it, it appears in the
/// inventory on the next refresh with no enabling step in chat.
/// The auto-connect home page DISPLAYS these connections; the
/// harness is the intelligence that CONFIGURES them — that split is
/// documented in docs/chat-harness.md.
library;

import '../state/app_state.dart';
import '../services/gps_positioning.dart';
import 'chat_harness.dart';
import 'chat_vision.dart';
import 'phone_tier.dart';

class AppStateChatSurface implements ChatActionSurface {
  AppStateChatSurface(this._state, {VisionService? vision})
      : _vision = vision;

  final AppState _state;

  /// The harness vision service, when the page attached one. The
  /// surface fills the snapshot's vision fields from it
  /// ([VisionService.latestDetections] and the freshness-gated
  /// [VisionService.visionConnected]) — the vision integration
  /// entry below is the same service's summary. Null in tests /
  /// bare surfaces — the fields are then empty/false and the
  /// entry is omitted, never invented. The page passes its
  /// `VisionService` here (see docs/vision-layer.md).
  final VisionService? _vision;

  @override
  double get dipThreshold => _state.settings.dipThreshold;
  @override
  double get wifiDipThresholdDb => _state.settings.wifiDipThresholdDb;
  @override
  int get confirmPolls => _state.settings.confirmPolls;
  @override
  int get baselineWindow => _state.settings.baselineWindow;
  @override
  double get pollInterval => _state.settings.pollInterval;
  @override
  bool get polling => _state.polling;
  @override
  bool get simulatedMode => _state.settings.simulatedMode;
  @override
  bool get alertsEnabled => _state.alertsEnabled;
  @override
  double get fetchVoiceRate => _state.fetchVoiceRate;
  @override
  ({double lat, double lon})? get gpsOrigin {
    final o = _state.gpsOrigin;
    return o == null ? null : (lat: o.lat, lon: o.lon);
  }

  @override
  String get gpsMessage => _state.gpsMessage ?? '';

  @override
  List<ChatRadioRef> get radios => [
        for (var i = 0; i < _state.radioConfigs.length; i++)
          ChatRadioRef(
            index: i,
            driverId: _state.radioConfigs[i].driverId,
            address: _state.radioConfigs[i].address,
            label: _state.radioConfigs[i].label,
            enabled: _state.radioConfigs[i].enabled,
          ),
      ];

  @override
  int findRadioIndex(String ref) {
    final needle = ref.trim().toLowerCase();
    final numbered = RegExp(r'^radio (\d+)$').firstMatch(needle);
    if (numbered != null) {
      final n = int.tryParse(numbered.group(1)!);
      if (n != null && n >= 1 && n <= _state.radioConfigs.length) {
        return n - 1;
      }
      return -1;
    }
    for (var i = 0; i < _state.radioConfigs.length; i++) {
      final c = _state.radioConfigs[i];
      if (c.label.toLowerCase() == needle) return i;
    }
    for (var i = 0; i < _state.radioConfigs.length; i++) {
      final c = _state.radioConfigs[i];
      if (c.driverId.toLowerCase() == needle) return i;
    }
    for (var i = 0; i < _state.radioConfigs.length; i++) {
      final c = _state.radioConfigs[i];
      if (c.address.toLowerCase() == needle) return i;
    }
    return -1;
  }

  @override
  Set<String> get nodeIds => _state.effectiveNodes.keys.toSet();

  @override
  Set<String> get linkKeys => _state.history.keys.toSet();

  @override
  ChatEventSummary? get latestEvent {
    if (_state.events.isEmpty) return null;
    final e = _state.events.first;
    return ChatEventSummary(
      id: AppState.triageKeyFor(e),
      linkKey: e.linkKey,
      timestamp: e.timestamp,
      sizeEstimate: e.sizeEstimate,
      dipDepth: e.dipDepth,
      aiLabel: e.aiLabel,
      aiConfidence: e.aiConfidence,
    );
  }

  @override
  bool isTriagedFalseAlarm(String eventId) =>
      _state.triage[eventId] == AppState.triageFalseAlarm;

  @override
  Future<bool> triageAsFalseAlarm(String eventId) async {
    final event = _state.events
        .where((e) => AppState.triageKeyFor(e) == eventId)
        .firstOrNull;
    if (event == null) return false;
    _state.triageEvent(event, AppState.triageFalseAlarm);
    return true;
  }

  @override
  ChatStatusSnapshot statusSnapshot() {
    final linkDrivers = <String, String>{
      for (final key in _state.history.keys)
        key: driverOf(chatSplitLinkKey(key).first),
    };
    return ChatStatusSnapshot(
      polling: _state.polling,
      simulatedMode: _state.settings.simulatedMode,
      driverCount: _state.driverStatuses.length,
      linkCount: _state.history.length,
      disturbedLinks: List.of(_state.disturbedLinks),
      linkDrivers: linkDrivers,
      latestEvent: latestEvent,
      integrations: integrations(),
      vision: _vision?.latestDetections ?? const [],
      visionConnected: _vision?.visionConnected() ?? false,
      visionEverConnected: _vision?.visionEverConnected ?? false,
      cameras: _vision == null ? const [] : _vision.cameras.values.toList(),
    );
  }

  @override
  List<ChatIntegration> integrations() {
    final out = <ChatIntegration>[];
    // Vision camera (OAK-D Pro tonight; any VISION source later):
    // auto-picked-up like every other integration — it appears
    // here once its bridge has talked, with no enabling step.
    // The entry comes from the vision service's freshness-gated
    // summary ([VisionService.visionIntegrationSummary]): it
    // checks EVERY fresh camera for a failing detector (N2) and
    // the gone-quiet detail always says since when (age of the
    // last announce). Status 'configured' stays the honest
    // "not live".
    final visionSummary = _vision?.visionIntegrationSummary();
    if (visionSummary != null) {
      out.add(ChatIntegration(
        id: visionSummary.id,
        kind: 'vision',
        label: visionSummary.label,
        status: visionSummary.status,
        detail: visionSummary.detail,
      ));
    }
    for (var i = 0; i < _state.radioConfigs.length; i++) {
      final c = _state.radioConfigs[i];
      final live = _state.polling && _state.statusFor(c) != null;
      out.add(ChatIntegration(
        id: 'radio:$i',
        kind: c.driverId.toLowerCase(),
        label: c.displayLabel,
        status: !c.enabled
            ? 'off'
            : live
                ? 'live'
                : 'configured',
        detail: c.driverId,
      ));
    }
    final tier = _state.phoneTier;
    if (tier.active) {
      for (final source in tier.availableSources) {
        out.add(ChatIntegration(
          id: 'phone:${source.name}',
          kind: 'phone',
          label: source.label,
          status: 'phone-only',
        ));
      }
    } else if (_state.settings.deviceSignaturesEnabled) {
      out.add(const ChatIntegration(
        id: 'library:signatures',
        kind: 'library',
        label: 'Signature library',
        status: 'configured',
      ));
    }
    return out;
  }

  // -- same setters the UI calls --

  @override
  void start() => _state.start();

  @override
  void stop() => _state.stop(operator: true);

  @override
  Future<void> setDipThreshold(double v) => _state.setDipThreshold(v);

  @override
  Future<void> setWifiDipThresholdDb(double v) =>
      _state.setWifiDipThresholdDb(v);

  @override
  Future<void> setConfirmPolls(int v) => _state.setConfirmPolls(v);

  @override
  Future<void> setBaselineWindow(int v) => _state.setBaselineWindow(v);

  @override
  Future<void> setPollInterval(double v) => _state.setPollInterval(v);

  @override
  Future<void> setAlertsEnabled(bool v) async {
    _state.setAlertsEnabled(v);
  }

  @override
  Future<void> setFetchVoiceEnabled(bool v) => _state.setFetchVoiceEnabled(v);

  @override
  Future<void> setFetchVoiceMuted(bool v) => _state.setFetchVoiceMuted(v);

  @override
  Future<void> setFetchVoiceRate(double r) => _state.setFetchVoiceRate(r);

  @override
  Future<void> setFetchNotificationsEnabled(bool v) =>
      _state.setFetchNotificationsEnabled(v);

  @override
  Future<void> setWifiVision(bool on) async {
    _state.toggleWifiVision(on);
  }

  @override
  Future<void> setAutoConnectSilvusUsb(bool v) =>
      _state.setAutoConnectSilvusUsb(v);

  @override
  Future<void> setRemoteIdEnabled(bool v) => _state.setRemoteIdEnabled(v);

  @override
  Future<void> setCotEmitEnabled(bool v) => _state.setCotEmitEnabled(v);

  @override
  Future<void> setCotListenEnabled(bool v) => _state.setCotListenEnabled(v);

  @override
  Future<void> setZmetaEnabled(bool v) => _state.setZmetaEnabled(v);

  @override
  Future<void> setCloudflareAuto(bool v) => _state.setCloudflareAuto(v);

  @override
  Future<void> setCotAirTypeThreshold(double v) =>
      _state.setCotAirTypeThreshold(v);

  @override
  Future<void> setCotPublishFloor(double v) => _state.setCotPublishFloor(v);

  @override
  Future<void> setCotCoincidenceRadiusM(double v) =>
      _state.setCotCoincidenceRadiusM(v);

  @override
  Future<void> setCotEmitUseMulticast(bool v) =>
      _state.setCotEmitUseMulticast(v);

  @override
  Future<void> setTileOneToOne(bool v) async {
    _state.setTileOneToOne(v);
  }

  @override
  Future<void> setLiveGpsFollow(bool v) async {
    _state.setLiveGpsFollow(v);
  }

  @override
  Future<void> setPhoneTierEnabled(bool v) => _state.setPhoneTierEnabled(v);

  @override
  Future<void> setDeviceSignaturesEnabled(bool v) =>
      _state.setDeviceSignaturesEnabled(v);

  @override
  Future<void> setRadioEnabled(int index, bool on) =>
      _state.setRadioEnabled(index, on);

  @override
  Future<bool> setGpsOriginHere() async {
    await _state.setGpsOriginHere();
    // Success is the origin-set message; a failed fix leaves a
    // GpsException message ("LOCATION PERMISSION DENIED.",
    // "GPS FIX TIMED OUT …") or a GPS ERROR instead.
    return (_state.gpsMessage ?? '').startsWith('ORIGIN SET');
  }

  @override
  Future<void> restoreGpsOrigin(({double lat, double lon})? previous) =>
      _state.restoreGpsOrigin(
        previous == null
            ? null
            : GpsOrigin(lat: previous.lat, lon: previous.lon),
      );

  @override
  Object? readSetting(String key) {
    switch (key) {
      case 'alerts_enabled':
        return _state.alertsEnabled;
      case 'fetch_voice_enabled':
        return _state.fetchVoiceEnabled;
      case 'fetch_voice_muted':
        return _state.fetchVoiceMuted;
      case 'fetch_voice_rate':
        return _state.fetchVoiceRate;
      case 'fetch_notifications_enabled':
        return _state.fetchNotificationsEnabled;
      case 'wifi_vision':
        return _state.wifiVisionEnabled;
      case 'auto_connect_silvus_usb':
        return _state.settings.autoConnectSilvusUsb;
      case 'remote_id_enabled':
        return _state.settings.remoteIdEnabled;
      case 'cot_emit_enabled':
        return _state.settings.cotEmitEnabled;
      case 'cot_listen_enabled':
        return _state.settings.cotListenEnabled;
      case 'zmeta_enabled':
        return _state.settings.zmetaEnabled;
      case 'cloudflare_auto':
        return _state.settings.zmetaCloudflareAuto;
      case 'cot_emit_use_multicast':
        return _state.settings.cotEmitUseMulticast;
      case 'cot_air_type_threshold':
        return _state.settings.cotAirTypeThreshold;
      case 'cot_publish_floor':
        return _state.settings.cotPublishFloor;
      case 'cot_coincidence_radius_m':
        return _state.settings.cotCoincidenceRadiusM;
      case 'tile_one_to_one':
        return _state.tileOneToOne;
      case 'live_gps_follow':
        return _state.liveGpsFollow;
      case 'phone_tier_enabled':
        return _state.settings.phoneTierEnabled;
      case 'device_signatures_enabled':
        return _state.settings.deviceSignaturesEnabled;
      default:
        // Full AppSettings registry: snake_case key -> camelCase
        // field via toJson (coverage-tested).
        final json = _state.settings.toJson();
        final camel = _snakeToCamel(key);
        if (camel == 'radioIp') return _state.settings.radioIp;
        if (camel == 'subnet') return _state.settings.subnet;
        if (json.containsKey(camel)) return json[camel];
        throw ArgumentError('Unknown chat setting: $key');
    }
  }

  static String _snakeToCamel(String key) {
    final parts = key.split('_');
    return parts.first +
        parts.skip(1).map((w) =>
            w.isEmpty ? w : w[0].toUpperCase() + w.substring(1)).join();
  }

  @override
  Future<void> applySetting(String key, Object value) async {
    // The key was validated against chatSettingSpecs by JevAction
    // before this runs; the switch below is the same allowlist a
    // second time (defense in depth — an unknown key throws here
    // rather than reaching any setter).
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
        final ok = await _state.setFetchNotificationsEnabled(value as bool);
        if (!ok) {
          throw StateError(
            'notification permission denied — trip notifications stay off',
          );
        }
        return;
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
        // Full AppSettings registry through the SAME apply path
        // the Settings screen uses (sanitize + persist + live
        // reconfigure). Confirmation already gated upstream.
        final camel = _snakeToCamel(key);
        if (!_state.settings.toJson().containsKey(camel) &&
            camel != 'radioIp' &&
            camel != 'subnet') {
          throw ArgumentError('Unknown chat setting: $key');
        }
        _state.applySettingField(camel, value);
        final actual = readSetting(key);
        if ('$actual' != '$value') {
          throw StateError(
              '$key applied as $actual (requested $value)');
        }
        return;
    }
  }

  @override
  void speakTest() => _state.speakFetchVoiceTest();

  @override
  Future<String> arcGisQuery(String kind, String arg) => switch (kind) {
        'elevation' => _state.arcGisElevationHere(),
        'geocode' => _state.arcGisGeocode(arg),
        'route' => _state.arcGisRouteTo(arg),
        _ => Future.value('Unknown ArcGIS query.'),
      };
}

/// Classifier seam over AppState: the latest event's AI label (or
/// null when the model hasn't produced one). The ML branch's models
/// attach their verdicts to the same event fields, so they flow
/// through this seam unchanged.
class AppStateClassifierSource implements ChatClassifierSource {
  AppStateClassifierSource(this._state);

  final AppState _state;

  @override
  bool get modelAvailable => _state.aiModelAvailable;

  @override
  String get modelName => 'disturbance classifier (synthetic-trained)';

  @override
  ClassifierVerdict? latestVerdict() {
    if (_state.events.isEmpty) return null;
    final e = _state.events.first;
    final label = e.aiLabel;
    final confidence = e.aiConfidence;
    if (label == null || confidence == null) return null;
    return ClassifierVerdict(
      label: label,
      confidence: confidence,
      modelName: modelName,
    );
  }
}
