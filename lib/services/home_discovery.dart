/// Home discovery — one device list for the home page (tab 0).
///
/// Unifies the sources Outride already has into a single list the
/// home page renders, with no new hardware behaviour:
///
/// 1. Passive announce listening on the shared UDP 49160 hub
///    ([NodeUdpHub]): any `{"type":"sensor_announce",...}` datagram,
///    any `kind` — VOXL today, generic kinds tomorrow. Malformed
///    announces are dropped silently, per the existing
///    [SensorProtocol] pattern. Listening is RX-only and starts at
///    boot, so a device is listed before Start is ever hit.
/// 2. The existing [DeviceAutoConnect] watchers (Silvus USB today):
///    validated candidates only, never a blind scan. A watcher only
///    ADDS a device; it never removes one.
/// 3. Remembered devices: a persisted known-device store (family,
///    address, label, role, transport, last seen). On launch the
///    store is reloaded and each entry is revalidated where its
///    family has a cheap handshake (Silvus) or by listening
///    (announce families). A device is NEVER deleted for being
///    absent — it is marked unavailable and stays saved.
/// 4. The shared 49160 hub also carries Fetch/LR20 bridge traffic:
///    the bridge sends `sensor_obs` BINARY for `lr20:fetch-ball` and
///    never sends a `sensor_announce`, so the ball cannot register
///    itself. Hearing that traffic is the Fetch detection signal
///    (see [isFetchBallTraffic]); AppState answers it by adding
///    FETCH + SENSOR BUS, the same pair the Add Radio form adds.
///
/// A full LAN subnet scan is NOT part of launch discovery. It stays
/// a one-tap action on the home page ("SCAN NETWORK") — see
/// [AppState.scanNetworkForHome].
///
/// Fusion-on-connect: a device that appears after launch joins the
/// fused picture automatically — AppState's announce/fetch callbacks
/// add the SENSOR BUS driver when it is missing, and [AppState]
/// restarts polling when already running, so the new driver's
/// observations flow into the existing fusion path. New connections
/// corroborate/upgrade only; the RF tripwire stays detection
/// authority.
///
/// Simulated mode does NOT gate auto-add: an announce or Fetch
/// traffic heard while simulated still adds the SENSOR BUS / FETCH
/// config (the flow tests pin this). A live ball near a sim session
/// therefore auto-adds a real config — a conscious call for Jeremy,
/// not an assumption; do not "fix" it unilaterally.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'device_autoconnect.dart';
import 'node_udp_hub.dart';
import 'plugin_probe.dart';
import 'radio_driver.dart';

/// The LR20 bridge's Sensor Protocol id for the Fetch ball
/// (outride-integrations-v3-build/lr20/lr20_bridge.py: `SENSOR_ID`).
/// The bridge sends BINARY observations for this id, never an
/// announce — hearing it is how the app knows a ball is out there.
const String fetchBallSensorId = 'lr20:fetch-ball';

/// One device's connection state on the home page.
enum HomeDeviceStatus {
  /// Saved / heard-of, reachability not yet proven this launch.
  discovering,

  /// A validated candidate is being added (config write in flight).
  connecting,

  /// Live right now (heard recently, or polling cleanly).
  connected,

  /// Was here, not heard / not answering now. Saved, never deleted.
  unavailable,

  /// Needs one operator tap on this page (add, scan, enable, …).
  /// The row always says why, in plain language.
  needsOneTap,

  /// Seen passively, never connected to (BLE advertisers, Wi-Fi APs
  /// in view). Observed, not paired, not a link.
  seen,
}

/// What one tap on the row does. The home page never sends the
/// operator to Settings for gear that is already known.
enum HomeTapAction {
  none,
  addFetchBall,
  scanNetwork,
  scanBle,
  startWifiSensing,
  checkTailscale,
  addRadio,
  enableRadio,
  enableAryaos,
  enableSparrow,
  enableAirspace,
  enableRemoteIdSentinel,
  enableAdos,
  enableMayara,
}

/// Where a home-page row came from.
enum HomeDeviceSource {
  announce,
  watcher,
  remembered,
  config,
  scan,
  ble,
  wifi,
  transport,
}

/// One entry in the home page's connection list.
class HomeDevice {
  HomeDevice({
    required this.key,
    required this.familyId,
    required this.address,
    required this.displayName,
    required this.role,
    required this.transport,
    this.port,
    required this.status,
    required this.reason,
    this.lastSeen,
    this.autoAdded = false,
    this.source = HomeDeviceSource.announce,
    this.tapAction = HomeTapAction.none,
    this.configIndex,
  });

  /// Dedupe key: `$familyId@$address`.
  final String key;
  final String familyId;

  /// Transport address: IP, sensor id, BLE id, BSSID, …
  final String address;
  final String displayName;

  /// Plain-language job, e.g. "RF TRIPWIRE", "PERCEPTION".
  final String role;

  /// How it connects: "USB", "UDP ANNOUNCE", "WI-FI", …
  final String transport;

  /// Physical port / endpoint, REAL values only: USB interface
  /// address, local UDP/TCP port, BLE address. Null when genuinely
  /// unknown — the UI then shows [address] instead. Never invented.
  final String? port;

  /// What the UI shows for the port line: the real port when known,
  /// else the transport address. Never blank, never invented.
  String get portLabel => port ?? address;

  /// Port labels that name where the device lives, not a port:
  /// shown bare, never as "PORT …". Anything else (a USB address,
  /// `UDP 49160`, `TCP 4403 · …`, a BLE address, a webhook URL) is a
  /// real endpoint and keeps the PORT prefix.
  static const placeholderPortLabels = <String>{
    'BLE',
    'ON-DEVICE',
    'KRAKEN WEB UI',
    'WEBHOOK',
    'SIMULATED',
    'NO ADDRESS',
    'ZEROTIER',
    'WIREGUARD',
    'TAILSCALE',
    'USB',
  };

  /// True when [portLabel] is a real endpoint (not a placeholder).
  /// The `ON-DEVICE · <bssid>` form is a location note too, not a
  /// port — the bare label covers the whole family.
  bool get hasRealPort =>
      !placeholderPortLabels.contains(portLabel) &&
      !portLabel.startsWith('ON-DEVICE');

  /// Display line for the port: `PORT <label>` for real endpoints,
  /// the bare label for placeholders (`PORT BLE` is not a port).
  String get portDisplay => hasRealPort ? 'PORT $portLabel' : portLabel;

  final HomeDeviceStatus status;

  /// Plain-language why, e.g. "Heard 4 s ago on UDP 49160" or
  /// "Saved — connects when you hit Start".
  final String reason;
  final DateTime? lastSeen;

  /// True when Outride added this device itself (watcher / heard
  /// traffic), not the operator.
  final bool autoAdded;
  final HomeDeviceSource source;
  final HomeTapAction tapAction;

  /// Index into AppState.radioConfigs when this row is a config.
  final int? configIndex;

  /// Short status word for the row chip.
  String get statusLabel => switch (status) {
        HomeDeviceStatus.discovering => 'FINDING',
        HomeDeviceStatus.connecting => 'CONNECTING',
        HomeDeviceStatus.connected => 'CONNECTED',
        HomeDeviceStatus.unavailable => 'UNAVAILABLE',
        HomeDeviceStatus.needsOneTap => 'NEEDS A TAP',
        HomeDeviceStatus.seen => 'SEEN',
      };

  HomeDevice copyWith({
    HomeDeviceStatus? status,
    String? reason,
    DateTime? lastSeen,
    bool? autoAdded,
    HomeDeviceSource? source,
    HomeTapAction? tapAction,
    int? configIndex,
    String? displayName,
    String? role,
    String? transport,
    String? port,
  }) =>
      HomeDevice(
        key: key,
        familyId: familyId,
        address: address,
        displayName: displayName ?? this.displayName,
        role: role ?? this.role,
        transport: transport ?? this.transport,
        port: port ?? this.port,
        status: status ?? this.status,
        reason: reason ?? this.reason,
        lastSeen: lastSeen ?? this.lastSeen,
        autoAdded: autoAdded ?? this.autoAdded,
        source: source ?? this.source,
        tapAction: tapAction ?? this.tapAction,
        configIndex: configIndex ?? this.configIndex,
      );
}

/// A remembered device: everything needed to recognise it again
/// next launch, without re-scanning. Persisted as JSON (see
/// [KnownDeviceStore]); an absent device is never deleted from it.
class KnownDevice {
  const KnownDevice({
    required this.familyId,
    required this.address,
    required this.label,
    required this.role,
    required this.transport,
    this.port,
    this.lastSeenMs,
  });

  final String familyId;
  final String address;
  final String label;
  final String role;
  final String transport;
  final String? port;
  final int? lastSeenMs;

  String get key => '$familyId@$address';

  Map<String, dynamic> toJson() => {
        'familyId': familyId,
        'address': address,
        'label': label,
        'role': role,
        'transport': transport,
        if (port != null) 'port': port,
        if (lastSeenMs != null) 'lastSeenMs': lastSeenMs,
      };

  static KnownDevice? fromJson(Map<String, dynamic> j) {
    final familyId = '${j['familyId'] ?? ''}'.trim();
    final address = '${j['address'] ?? ''}'.trim();
    if (familyId.isEmpty || address.isEmpty) return null;
    final label = '${j['label'] ?? ''}'.trim();
    final role = '${j['role'] ?? ''}'.trim();
    final transport = '${j['transport'] ?? ''}'.trim();
    final port = j['port'];
    final lastSeenMs = j['lastSeenMs'];
    return KnownDevice(
      familyId: familyId,
      address: address,
      label: label.isEmpty ? address : label,
      role: role.isEmpty ? 'DEVICE' : role,
      transport: transport.isEmpty ? 'UNKNOWN' : transport,
      port: port is String && port.trim().isNotEmpty ? port : null,
      lastSeenMs: lastSeenMs is num ? lastSeenMs.toInt() : null,
    );
  }
}

/// JSON persistence for the known-device store. Pure functions so
/// tests can round-trip without SharedPreferences; AppState supplies
/// the load/save closures that read/write the prefs key.
class KnownDeviceStore {
  /// Encode, deduped by key (last write wins).
  static String encode(List<KnownDevice> devices) {
    final byKey = <String, KnownDevice>{};
    for (final d in devices) {
      byKey[d.key] = d;
    }
    return jsonEncode([for (final d in byKey.values) d.toJson()]);
  }

  /// Decode; corrupt entries are skipped, never thrown. Returns
  /// null when the stored string is not a JSON list at all.
  static List<KnownDevice>? decode(String? raw) {
    if (raw == null) return null;
    try {
      final list = jsonDecode(raw) as List;
      final out = <KnownDevice>[];
      final seen = <String>{};
      for (final e in list) {
        if (e is! Map<String, dynamic>) continue;
        final d = KnownDevice.fromJson(e);
        if (d == null || !seen.add(d.key)) continue;
        out.add(d);
      }
      return out;
    } catch (_) {
      return null;
    }
  }
}

/// One parsed `sensor_announce` datagram, any kind. The VOXL-only
/// parser ([SensorProtocol.parseVoxlAnnounceJson]) stays untouched;
/// this is the generic form the home page lists.
class GenericAnnounce {
  const GenericAnnounce({
    required this.kind,
    required this.sensorId,
    this.model,
    this.sdk,
  });

  /// Lowercased kind as sent, e.g. "voxl", "fetch".
  final String kind;
  final String sensorId;
  final String? model;
  final String? sdk;

  String get displayName => model ?? sensorId;
}

/// Parse one `sensor_announce` datagram. Never throws; returns null
/// for anything that is not a well-formed announce — the caller
/// drops it silently, never counts it malformed, per the existing
/// announce pattern.
GenericAnnounce? parseGenericAnnounce(String text) {
  try {
    final j = jsonDecode(text);
    if (j is! Map<String, dynamic>) return null;
    if ('${j['type']}' != 'sensor_announce') return null;
    final kind = _label('${j['kind'] ?? ''}').toLowerCase();
    if (kind.isEmpty) return null;
    final sensorId = _id('${j['sensor'] ?? ''}');
    if (sensorId.isEmpty) return null;
    final model = j['model'];
    final sdk = j['sdk'];
    return GenericAnnounce(
      kind: kind,
      sensorId: sensorId,
      model: model is String && model.trim().isNotEmpty
          ? _label(model)
          : null,
      sdk: sdk is String && sdk.trim().isNotEmpty ? _label(sdk) : null,
    );
  } catch (_) {
    return null;
  }
}

String _label(String s) {
  final t = s.trim().replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '');
  return t.length > 48 ? t.substring(0, 48) : t;
}

String _id(String s) {
  final t = s.trim();
  return t.length > 48 ? t.substring(0, 48) : t;
}

/// Fetch-shaped fields of a bench FUSED event (see FetchEvent's wire
/// format). The FUSED branch of [isFetchBallTraffic] requires at
/// least one: a bare `{"event":"FUSED"}` from any other sender must
/// not auto-add hardware.
const _fetchFusedFields = <String>{
  'mag_g',
  'mic_rms',
  'accel_trip',
  'mic_trip',
  'mmwave_trip',
  'ble_trip',
  'wifi_trip',
  'ble_nearby',
  'wifi_beacons',
};

/// True when [text] is Fetch/LR20 bridge traffic: a Sensor Protocol
/// BINARY observation for `lr20:fetch-ball`, or a Fetch FUSED event.
/// The bridge never sends `sensor_announce`, so this traffic sniff
/// is the only way the app can know a ball is out there. Never
/// throws; non-JSON and other traffic return false.
bool isFetchBallTraffic(String text) {
  try {
    final j = jsonDecode(text);
    if (j is! Map<String, dynamic>) return false;
    if ('${j['type']}' == 'sensor_obs' &&
        '${j['obs']}' == 'BINARY' &&
        '${j['sensor']}' == fetchBallSensorId) {
      return true;
    }
    // Bench FUSED JSON (FetchDriver's own wire format) has no
    // "type" key — it is {"event":"FUSED",...}. Scoped: at least one
    // Fetch-shaped field must be present, so a bare FUSED event
    // from any other sender cannot auto-add a ball.
    if ('${j['event']}' == 'FUSED' &&
        _fetchFusedFields.any(j.containsKey)) {
      return true;
    }
    return false;
  } catch (_) {
    return false;
  }
}

/// Plain-language role for a device family.
String roleForFamily(String familyId, {String? kind}) {
  switch (familyId) {
    case 'silvus':
      return 'RF TRIPWIRE';
    case 'meshtastic':
      return 'MESH LINK HEALTH';
    case 'sensor':
      return 'SENSOR BUS (CORROBORATION)';
    case 'fetch':
      return 'THROWABLE SENSOR BALL';
    case 'esp32':
      return 'ESP32 NODE BEACONS';
    case 'sdr':
      return 'SDR SWEEP';
    case 'kraken':
      return 'DF BEARINGS';
    case 'camera':
      return 'CAMERA CONFIRM';
    case 'aryaos':
      return 'COOPERATIVE TRACKS (CORROBORATION)';
    case 'sparrow':
      return 'REMOTE ID / DRONEID (CORROBORATION)';
    case 'airspace':
      return 'REMOTE ID RECEIVER (CORROBORATION)';
    case 'remoteid-sentinel':
      return 'REMOTE ID + SPOOF GRADING (CORROBORATION)';
    case 'ados':
      return 'TELEMETRY + VISION (CORROBORATION)';
    case 'mayara':
      return 'MARINE RADAR ARPA (CORROBORATION)';
    case 'voxl':
      return 'PERCEPTION (DETECT + VIO)';
    case 'ble':
      return 'BLUETOOTH ADVERTISER';
    case 'sim':
      return 'SIMULATED MESH';
    default:
      if (kind != null && kind.isNotEmpty) {
        return '${kind.toUpperCase()} SENSOR';
      }
      return 'DEVICE';
  }
}

/// Real port/endpoint label for a radio config. Every value here is
/// derived from code that already states it — never invented:
///
/// - Silvus USB: the USB-subnet interface address itself
///   (172.17.97.x; the radio answers at .182).
/// - Silvus LAN: `:80` — [SilvusApi] builds `http://$ip…` URIs with
///   no explicit port, so the HTTP default is the real port.
/// - Meshtastic: TCP 4403 — the client-API port [RadioDiscovery]
///   probes ([discovery.dart]).
/// - SDR: the configured listen endpoint; the Radios screen prefills
///   `127.0.0.1:49161`.
/// - Kraken: the configured address; the Radios screen prefills
///   `127.0.0.1:8081` (web UI).
/// - sensor / esp32 / fetch: the shared UDP 49160 hub — they listen,
///   they never dial.
/// - camera: the configured webhook/ONVIF address.
/// - sim: simulated, no port.
String portLabelForConfig(RadioConfig c) {
  switch (c.driverId) {
    case 'silvus':
      if (c.address.startsWith(SilvusUsbWatcher.usbSubnetPrefix)) {
        return 'USB · ${c.address}';
      }
      return 'LAN ${c.address}:80';
    case 'meshtastic':
      return 'TCP 4403 · ${c.address}';
    case 'sdr':
      return c.address.isEmpty ? 'UDP 49161' : c.address;
    case 'kraken':
      return c.address.isEmpty ? 'KRAKEN WEB UI' : c.address;
    case 'sensor':
    case 'esp32':
    case 'fetch':
      return 'UDP 49160';
    case 'camera':
      return c.address.isEmpty ? 'WEBHOOK' : c.address;
    case 'sim':
      return 'SIMULATED';
    default:
      return c.address.isEmpty ? 'NO ADDRESS' : c.address;
  }
}

/// Home-list key for the config at [index] of [configs].
///
/// Most configs key by `$driverId@$address`. FETCH configs all share
/// a blank address (a ball listens, it never dials), so two balls
/// would collapse into one row — and one ENABLE tap. Fetch configs
/// key by their 1-based ordinal among the fetch configs in the list
/// (`fetch@ball-1`, `fetch@ball-2`), so each ball gets its own row,
/// status, and tap target. The heard-traffic row uses `fetch@ball-1`
/// (the first ball) so it promotes into the first config row.
String homeKeyForConfig(List<RadioConfig> configs, int index) {
  final c = configs[index];
  if (c.driverId != 'fetch') return '${c.driverId}@${c.address}';
  var ordinal = 0;
  for (var i = 0; i <= index; i++) {
    if (configs[i].driverId == 'fetch') ordinal++;
  }
  return 'fetch@ball-$ordinal';
}

/// Discovery coordinator: passive announce listening + family
/// watchers + remembered devices, merged into one deduped list.
///
/// Owns the [DeviceAutoConnect] coordinator (one timer, all enabled
/// watchers) and the 49160 hub listener. AppState owns the policy
/// callbacks (what happens when a device appears); this class only
/// reports and lists. Never deletes a device; staleness only flips
/// the status to unavailable.
class HomeDiscovery extends ChangeNotifier {
  HomeDiscovery({
    required this.watchers,
    required this.onCandidate,
    required this.onAnnounce,
    required this.onFetchTraffic,
    Future<void> Function(void Function(String))? ensureListening,
    void Function(void Function(String))? releaseListening,
    Future<String?> Function()? loadKnown,
    Future<void> Function(String)? saveKnown,
    DateTime Function()? now,
    this.staleAfter = const Duration(seconds: 90),
    this.pollInterval = const Duration(seconds: 5),
    this.watchersEnabled = true,
  })  : _ensureListening = ensureListening ?? NodeUdpHub.ensureListening,
        _releaseListening = releaseListening ?? NodeUdpHub.release,
        _usesRealHub = ensureListening == null,
        _loadKnown = loadKnown,
        _saveKnown = saveKnown,
        _now = now ?? DateTime.now;

  final List<DeviceWatcher> watchers;

  /// A validated, not-yet-known watcher candidate (AppState adds
  /// the radio config).
  final Future<void> Function(AutoConnectCandidate candidate) onCandidate;

  /// A well-formed `sensor_announce`, any kind (AppState ensures
  /// the SENSOR BUS ingest path exists).
  final Future<void> Function(GenericAnnounce announce) onAnnounce;

  /// Fetch/LR20 bridge traffic heard on UDP 49160 (AppState adds
  /// FETCH + SENSOR BUS).
  final Future<void> Function() onFetchTraffic;

  final Future<void> Function(void Function(String)) _ensureListening;
  final void Function(void Function(String)) _releaseListening;

  /// True when the default hub listener is in use: only then do the
  /// hub's own bind flags mean anything. An injected (test) listener
  /// reports success by returning normally.
  final bool _usesRealHub;
  final Future<String?> Function()? _loadKnown;
  final Future<void> Function(String)? _saveKnown;
  final DateTime Function() _now;

  /// An announce unheard for longer than this reads UNAVAILABLE
  /// (VOXL re-announces every 30 s; 90 s is three missed beats).
  final Duration staleAfter;
  final Duration pollInterval;

  /// Family watchers run only when true (the Silvus-USB setting and
  /// live mode; AppState owns the switch).
  bool watchersEnabled;

  /// Last hub bind failure, or null when listening. The home page
  /// says "cannot listen" instead of claiming to listen.
  String? listenError;

  final Map<String, HomeDevice> _devices = {};
  final Map<String, KnownDevice> _known = {};

  /// Keys with a live radio config. Watcher dedupe ([isKnown])
  /// checks ONLY this set: a remembered-but-unconfigured device
  /// must still be reported by its watcher so it can be auto-added
  /// — checking all of [_devices] would swallow it forever.
  final Set<String> _configKeys = {};

  DeviceAutoConnect? _coordinator;
  Timer? _staleTimer;
  bool _started = false;
  bool _storeLoaded = false;
  bool _listening = false;
  bool _disposed = false;

  /// Merged list, connected first, then finding/connecting, then
  /// seen, then needs-a-tap, then unavailable; alphabetical inside
  /// each band so the list never jumps around.
  List<HomeDevice> get devices {
    final list = _devices.values.toList();
    int rank(HomeDevice d) => switch (d.status) {
          HomeDeviceStatus.connected => 0,
          HomeDeviceStatus.discovering => 1,
          HomeDeviceStatus.connecting => 1,
          HomeDeviceStatus.seen => 2,
          HomeDeviceStatus.needsOneTap => 3,
          HomeDeviceStatus.unavailable => 4,
        };
    list.sort((a, b) {
      final r = rank(a).compareTo(rank(b));
      return r != 0 ? r : a.displayName.compareTo(b.displayName);
    });
    return List.unmodifiable(list);
  }

  /// Known devices, for tests and for AppState's revalidation.
  List<KnownDevice> get knownDevices => List.unmodifiable(_known.values);

  /// Start listening + watching. Safe to call twice; failure-safe —
  /// a bind failure is recorded on [listenError] and retried on the
  /// next tick, never thrown. Dispose-safe: a dispose that lands
  /// while the async store load is still in flight stops the start
  /// from creating timers afterwards.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    await _loadKnownStore();
    _storeLoaded = true;
    if (_disposed) return;
    _startCoordinator();
    _staleTimer =
        Timer.periodic(pollInterval, (_) => _tickStaleness(_now()));
    await _ensureListen();
  }

  /// Store-only start for the web sim: load the remembered rows and
  /// nothing else — no UDP bind (the web sim has no socket), no
  /// watcher coordinator, no timers. AppState syncs the saved
  /// configs over the rows afterwards. Idempotent.
  Future<void> startStoreOnly() async {
    if (_storeLoaded) return;
    _storeLoaded = true;
    await _loadKnownStore();
  }

  Future<void> _loadKnownStore() async {
    final load = _loadKnown;
    if (load == null) return;
    try {
      final decoded = KnownDeviceStore.decode(await load());
      if (decoded == null) return;
      for (final d in decoded) {
        // Legacy key: pre-B2 stores remembered the heard-traffic row
        // under the bare 'fetch@' key; the first ball is now
        // 'fetch@ball-1'. Re-key so the saved row promotes into the
        // first ball's config row instead of doubling it.
        final storeKey = d.key == 'fetch@' ? 'fetch@ball-1' : d.key;
        _known[storeKey] = d;
        // A fresher row already exists for this key (config, announce,
        // watcher): the saved snapshot must not clobber it. Which
        // landed first depends on async ordering (configs load vs
        // discovery start), so either order ends on the live row.
        if (_devices.containsKey(storeKey)) continue;
        // Remembered rows start FINDING: revalidation (listener /
        // watcher / probe) promotes or demotes them below.
        _devices[storeKey] = HomeDevice(
          key: storeKey,
          familyId: d.familyId,
          address: d.address,
          displayName: d.label,
          role: d.role,
          transport: d.transport,
          port: d.port,
          status: HomeDeviceStatus.discovering,
          reason: 'Saved — checking if it is here',
          lastSeen: d.lastSeenMs == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(d.lastSeenMs!),
          source: HomeDeviceSource.remembered,
        );
      }
    } catch (_) {}
    notifyListeners();
  }

  void _startCoordinator() {
    _coordinator?.stop();
    _coordinator = null;
    if (!watchersEnabled || watchers.isEmpty) return;
    _coordinator = DeviceAutoConnect(
      watchers: watchers,
      pollInterval: pollInterval,
      onCandidate: (c) async {
        _noteCandidate(c);
        await onCandidate(c);
      },
      isKnown: (familyId, address) =>
          _configKeys.contains('$familyId@$address'),
    );
    _coordinator!.start();
  }

  /// The Silvus-USB setting changed (or live/sim flipped): restart
  /// the watcher coordinator under the new switch.
  void setWatchersEnabled(bool v) {
    if (watchersEnabled == v) return;
    watchersEnabled = v;
    if (_started) _startCoordinator();
    notifyListeners();
  }

  Future<void> _ensureListen() async {
    if (_disposed || _listening) return;
    try {
      await _ensureListening(_onDatagram);
      if (_disposed) {
        // Dispose landed during the bind: release the just-bound
        // listener at once, before any datagram can fire callbacks
        // into a disposed AppState.
        try {
          _releaseListening(_onDatagram);
        } catch (_) {}
        return;
      }
      _listening = true;
      listenError = _usesRealHub
          ? (NodeUdpHub.isBound ? null : NodeUdpHub.lastError)
          : null;
    } catch (e) {
      listenError = 'cannot listen on UDP 49160: $e';
    }
    notifyListeners();
  }

  /// One hub datagram (text). Never throws.
  void datagramForTest(String text) => _onDatagram(text);

  void _onDatagram(String text) {
    try {
      // Fetch traffic first: the bridge never announces, so its
      // BINARY/FUSED datagrams are the only Fetch signal.
      if (isFetchBallTraffic(text)) {
        _noteFetchTraffic();
        unawaited(onFetchTraffic());
      }
      final a = parseGenericAnnounce(text);
      if (a == null) return;
      _noteAnnounce(a);
      unawaited(onAnnounce(a));
    } catch (_) {
      // A listener must never take down the hub fan-out.
    }
  }

  void _noteFetchTraffic() {
    final now = _now();
    // Key 'fetch@ball-1': the FETCH config carries a blank address (it
    // listens, it never dials), so the heard-traffic row and the first
    // ball's config row are the SAME row — one ball, not two. syncConfigs
    // promotes this row to a config row when FETCH is added; a second
    // ball gets 'fetch@ball-2' (see [homeKeyForConfig]).
    const key = 'fetch@ball-1';
    final existing = _devices[key];
    if (existing != null) {
      _devices[key] = existing.copyWith(
        status: HomeDeviceStatus.connected,
        reason: 'Ball traffic heard on UDP 49160',
        lastSeen: now,
        // Heard traffic re-sources the row as announced: the
        // staleness tick only ages announce-sourced rows.
        source: HomeDeviceSource.announce,
      );
    } else {
      _devices[key] = HomeDevice(
        key: key,
        familyId: 'fetch',
        address: '',
        displayName: 'FETCH BALL',
        role: roleForFamily('fetch'),
        transport: 'UDP 49160',
        port: 'UDP 49160',
        status: HomeDeviceStatus.connected,
        reason: 'Ball traffic heard on UDP 49160',
        lastSeen: now,
        source: HomeDeviceSource.announce,
      );
    }
    _remember(_devices[key]!);
    notifyListeners();
  }

  void _noteAnnounce(GenericAnnounce a) {
    final now = _now();
    final key = '${a.kind}@${a.sensorId}';
    final existing = _devices[key];
    final role = roleForFamily(a.kind, kind: a.kind);
    if (existing != null) {
      _devices[key] = existing.copyWith(
        status: HomeDeviceStatus.connected,
        reason: 'Heard on UDP 49160 — announcing',
        lastSeen: now,
        // A remembered row that announces re-sources as announced:
        // the staleness tick only ages announce-sourced rows.
        source: HomeDeviceSource.announce,
      );
    } else {
      _devices[key] = HomeDevice(
        key: key,
        familyId: a.kind,
        address: a.sensorId,
        displayName: a.displayName.toUpperCase(),
        role: role,
        transport: 'UDP ANNOUNCE',
        port: 'UDP 49160',
        status: HomeDeviceStatus.connected,
        reason: 'Announced just now — UDP 49160',
        lastSeen: now,
        source: HomeDeviceSource.announce,
      );
    }
    _remember(_devices[key]!);
    notifyListeners();
  }

  static String _age(DateTime now, DateTime? last) {
    if (last == null) return 'just now';
    final s = now.difference(last).inSeconds;
    if (s < 5) return 'just now';
    return '$s s ago';
  }

  void _noteCandidate(AutoConnectCandidate c) {
    // Validated success clears any earlier failure banner/row for
    // this family (e.g. Silvus handshake failed while booting).
    for (final r in _pluginReports
        .where((r) => r.familyId == c.familyId)
        .map((r) => r.id)
        .toList()) {
      _pluginReports.removeWhere((x) => x.id == r);
      _dismissedPluginIds.remove(r);
      _devices.remove('plugin@$r');
    }
    final key = '${c.familyId}@${c.address}';
    final existing = _devices[key];
    if (existing != null) {
      // A remembered row for this device already exists: promote it
      // to CONNECTING rather than duplicating it.
      _devices[key] = existing.copyWith(
        status: HomeDeviceStatus.connecting,
        reason: 'Validated — adding',
        lastSeen: _now(),
        autoAdded: true,
      );
      notifyListeners();
      return;
    }
    _devices[key] = HomeDevice(
      key: key,
      familyId: c.familyId,
      address: c.address,
      displayName: c.label.toUpperCase(),
      role: roleForFamily(c.familyId),
      transport: c.familyId == 'silvus' ? 'USB' : 'WATCHER',
      port: c.familyId == 'silvus' ? 'USB · ${c.address}' : c.address,
      status: HomeDeviceStatus.connecting,
      reason: 'Validated — adding',
      lastSeen: _now(),
      autoAdded: true,
      source: HomeDeviceSource.watcher,
    );
    notifyListeners();
  }

  /// A LAN-scan hit, offered one tap away: never auto-added (a scan
  /// hit is a candidate, not a validated device).
  void noteScanResult({
    required String familyId,
    required String address,
    required String label,
  }) {
    final key = '$familyId@$address';
    if (_devices.containsKey(key)) return;
    _devices[key] = HomeDevice(
      key: key,
      familyId: familyId,
      address: address,
      displayName: label.toUpperCase(),
      role: roleForFamily(familyId),
      transport: 'LAN SCAN',
      port: portLabelForConfig(
        RadioConfig(driverId: familyId, address: address),
      ),
      status: HomeDeviceStatus.needsOneTap,
      reason: 'Found on the network — tap to add',
      tapAction: HomeTapAction.addRadio,
      source: HomeDeviceSource.scan,
    );
    notifyListeners();
  }

  /// Latest plug-in reports (newest first, capped). The home page
  /// banners the newest undismissed failure so a plug-in that
  /// cannot connect says why, in plain language, instead of
  /// failing silently.
  final List<PlugInReport> _pluginReports = [];
  final Set<String> _dismissedPluginIds = {};
  List<PlugInReport> get pluginReports =>
      List.unmodifiable(_pluginReports);

  /// Newest undismissed cannot-connect report, for the banner.
  /// An unrelated device connecting does NOT hide it; success or
  /// unplug of the SAME device clears it (notePlugInCleared).
  PlugInReport? get latestPluginFailure {
    for (final r in _pluginReports) {
      if (r.outcome == PlugInOutcome.cannotConnect &&
          !_dismissedPluginIds.contains(r.id)) {
        return r;
      }
    }
    return null;
  }

  void dismissPluginFailure() {
    final f = latestPluginFailure;
    if (f == null) return;
    _dismissedPluginIds.add(f.id);
    _devices.remove('plugin@${f.id}');
    notifyListeners();
  }

  /// The device connected (real driver/feed proved it) or was
  /// unplugged: clear its plug-in row, banner, and dismissal so a
  /// future replug/failure reports fresh.
  void notePlugInCleared(String id) {
    _pluginReports.removeWhere((r) => r.id == id);
    _dismissedPluginIds.remove(id);
    _devices.remove('plugin@$id');
    notifyListeners();
  }

  /// A device was plugged in / appeared and was identified
  /// (plugin_probe.dart). Row status is CONNECTING or UNAVAILABLE
  /// with the plain reason — never CONNECTED: only the real
  /// driver/feed proves that, and syncConfigs removes the plug-in
  /// row when the family's config lands.
  void notePlugInReport(PlugInReport r) {
    if (_disposed) return;
    _pluginReports
      ..removeWhere((x) => x.id == r.id)
      ..insert(0, r);
    if (_pluginReports.length > 8) {
      _pluginReports.removeRange(8, _pluginReports.length);
    }
    _devices['plugin@${r.id}'] = HomeDevice(
      key: 'plugin@${r.id}',
      familyId: r.familyId ?? 'plugin',
      address: r.port ?? r.transport,
      displayName: r.name.toUpperCase(),
      role: roleForFamily(r.familyId ?? ''),
      transport: r.transport,
      port: r.port,
      status: r.outcome == PlugInOutcome.connecting
          ? HomeDeviceStatus.connecting
          : HomeDeviceStatus.unavailable,
      reason: '${r.reason} ${r.nextStep}',
      lastSeen: _now(),
      autoAdded: true,
      source: HomeDeviceSource.watcher,
    );
    notifyListeners();
  }

  /// Sync the configured radios into the list. Config rows win over
  /// remembered/announced rows with the same key (a Silvus USB
  /// watcher hit and its config are one device, not two). Call after
  /// every add/remove/enable/start/stop and once after the saved
  /// radios load.
  ///
  /// [configIndexByKey] maps a config key to its index in the
  /// operator's radio list (for the ENABLE tap). Callers pass null
  /// for entries that are not in that list — ad-hoc pollers such as
  /// the SIMULATED mesh, which [AppState.start] builds without
  /// adding to `radioConfigs`. When omitted, the index is the
  /// position in [configs].
  void syncConfigs(
    List<RadioConfig> configs, {
    required bool polling,
    required Map<String, DriverStatus> statusByKey,
    Map<String, int>? configIndexByKey,
  }) {
    // Cheap change gate: this runs on the 1 s watchdog tick while
    // polling, so a no-op sync must not notify (and must not
    // rewrite the known store) every second.
    final before = _signature();
    final configKeys = <String>{};
    for (var i = 0; i < configs.length; i++) {
      final c = configs[i];
      // Fetch balls share driverId+address, so the key is the
      // per-ball home key (see [homeKeyForConfig]) — never the bare
      // driverId@address, which collapsed two balls into one row.
      final key = homeKeyForConfig(configs, i);
      configKeys.add(key);
      final st = statusByKey[key];
      final (status, reason) = _configStatus(c, polling, st);
      final existing = _devices[key];
      _devices[key] = HomeDevice(
        key: key,
        familyId: c.driverId,
        address: c.address,
        displayName: c.displayLabel.toUpperCase(),
        role: roleForFamily(c.driverId),
        transport: c.driverId == 'silvus' &&
                c.address.startsWith(SilvusUsbWatcher.usbSubnetPrefix)
            ? 'USB'
            : c.driverId == 'sensor' ||
                    c.driverId == 'esp32' ||
                    c.driverId == 'fetch'
                ? 'UDP 49160'
                : 'NETWORK',
        port: portLabelForConfig(c),
        status: status,
        reason: reason,
        lastSeen: existing?.lastSeen,
        autoAdded: existing?.autoAdded ?? false,
        source: HomeDeviceSource.config,
        tapAction: c.enabled ? HomeTapAction.none : HomeTapAction.enableRadio,
        configIndex:
            configIndexByKey == null ? i : configIndexByKey[key],
      );
      // A config is a remembered device by definition — except an
      // ad-hoc poller (SIMULATED mesh, replay), which only exists
      // while it runs and must vanish on Stop, not linger as a
      // remembered "tap to add it back" row.
      if (configIndexByKey == null || configIndexByKey.containsKey(key)) {
        _remember(_devices[key]!);
      }
    }
    _configKeys
      ..clear()
      ..addAll(configKeys);
    // A landed config owns its device: drop plug-in rows (and
    // their failure banners) for families now configured, so a
    // validated Silvus / manually added Meshtastic does not leave
    // a duplicate CONNECTING or CAN'T CONNECT row behind.
    final configFamilies = configs.map((c) => c.driverId).toSet();
    final stalePlugin = _pluginReports
        .where((r) => r.familyId != null && configFamilies.contains(r.familyId))
        .map((r) => r.id)
        .toList();
    for (final id in stalePlugin) {
      _pluginReports.removeWhere((r) => r.id == id);
      _dismissedPluginIds.remove(id);
      _devices.remove('plugin@$id');
    }
    // Drop config rows whose config is gone — but keep the known
    // store entry: a removed radio is still remembered as a device
    // (it can be re-added with one tap from the remembered row).
    final removedKeys = _devices.entries
        .where((e) =>
            e.value.source == HomeDeviceSource.config &&
            !configKeys.contains(e.key))
        .map((e) => e.key)
        .toList();
    for (final k in removedKeys) {
      final known = _known[k];
      if (known != null) {
        _devices[k] = HomeDevice(
          key: k,
          familyId: known.familyId,
          address: known.address,
          displayName: known.label,
          role: known.role,
          transport: known.transport,
          port: known.port,
          status: HomeDeviceStatus.needsOneTap,
          reason: 'Removed — tap to add it back',
          tapAction: HomeTapAction.addRadio,
          source: HomeDeviceSource.remembered,
        );
      } else {
        _devices.remove(k);
      }
    }
    if (_signature() != before) notifyListeners();
  }

  /// Cheap fingerprint of the visible list (key + status + reason):
  /// the change gate for [syncConfigs].
  String _signature() => [
        for (final d in _devices.values)
          '${d.key}|${d.status.name}|${d.reason}',
      ].join(';');

  (HomeDeviceStatus, String) _configStatus(
    RadioConfig c,
    bool polling,
    DriverStatus? st,
  ) {
    if (!c.enabled) {
      return (
        HomeDeviceStatus.needsOneTap,
        'Disabled — tap to enable',
      );
    }
    if (!polling) {
      return (
        HomeDeviceStatus.discovering,
        'Saved — connects when you hit Start',
      );
    }
    if (st == null) {
      return (HomeDeviceStatus.connecting, 'Starting…');
    }
    if (st.error != null && st.error!.isNotEmpty) {
      final f = plainConnectFailure(st.error!);
      return (HomeDeviceStatus.unavailable,
          "Can't connect: ${f.cause}. ${f.nextStep}");
    }
    if (st.lastPoll == null) {
      return (HomeDeviceStatus.connecting, 'Waiting for first data');
    }
    // Listen-only UDP drivers (Fetch/sensor/esp32): polling the
    // empty socket is not "connected" — only heard traffic is.
    // Live Dec 14: home said CONNECTED while Radios & Networks
    // showed no link, because no receiver/bridge was feeding
    // UDP 49160 at all.
    if ((c.driverId == 'fetch' ||
            c.driverId == 'sensor' ||
            c.driverId == 'esp32') &&
        st.linkCount == 0 &&
        st.eventsHeard == 0) {
      return (
        HomeDeviceStatus.connecting,
        c.driverId == 'fetch'
            ? 'Listening on UDP 49160 — no events yet. Plug in '
                'the receiver and start the bridge.'
            : 'Listening on UDP 49160 — no events yet.',
      );
    }
    return (HomeDeviceStatus.connected, 'Live — polling');
  }


  /// Staleness tick: announce-sourced devices unheard past
  /// [staleAfter] go UNAVAILABLE (kept, never deleted), and
  /// remembered rows never heard this launch demote after the first
  /// sweep. Also retries a failed hub bind.
  void _tickStaleness(DateTime now) {
    var changed = false;
    if (!_listening) {
      unawaited(_ensureListen());
    }
    for (final e in _devices.entries.toList()) {
      final d = e.value;
      if (d.source == HomeDeviceSource.remembered &&
          d.status == HomeDeviceStatus.discovering) {
        // Remembered, never heard this launch: one sweep (5 s) is the
        // grace period — a watcher claim or an announce would already
        // have re-sourced the row. Demote, never delete; hearing it
        // later promotes the same row back to CONNECTED.
        _devices[e.key] = d.copyWith(
          status: HomeDeviceStatus.unavailable,
          reason: 'Saved — not heard this launch',
        );
        changed = true;
        continue;
      }
      if (d.source != HomeDeviceSource.announce) continue;
      if (d.status != HomeDeviceStatus.connected) continue;
      final last = d.lastSeen;
      if (last == null) continue;
      if (now.difference(last) > staleAfter) {
        _devices[e.key] = d.copyWith(
          status: HomeDeviceStatus.unavailable,
          reason: 'Last heard ${_age(now, last)} — still saved',
        );
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  /// Test seam: run one staleness tick at [now].
  @visibleForTesting
  void tickStalenessForTest(DateTime now) => _tickStaleness(now);

  /// Test seam: run one watcher poll tick now (no timer).
  @visibleForTesting
  Future<void> pollWatchersForTest() async {
    if (!watchersEnabled) return;
    for (final w in watchers) {
      late final List<AutoConnectCandidate> found;
      try {
        found = await w.poll();
      } catch (_) {
        continue;
      }
      for (final c in found) {
        if (_configKeys.contains('${c.familyId}@${c.address}')) continue;
        _noteCandidate(c);
        await onCandidate(c);
      }
    }
  }

  /// A timestamp-only change to a remembered row is persisted only
  /// once lastSeen has moved by at least this much — otherwise every
  /// VOXL announce (30 s) and every Fetch datagram would rewrite
  /// SharedPreferences for a timestamp nobody reads at that rate.
  static const _lastSeenWriteGap = Duration(seconds: 10);

  void _remember(HomeDevice d) {
    final next = KnownDevice(
      familyId: d.familyId,
      address: d.address,
      label: d.displayName,
      role: d.role,
      transport: d.transport,
      port: d.port,
      lastSeenMs: d.lastSeen?.millisecondsSinceEpoch,
    );
    final prev = _known[d.key];
    // Unchanged entry: no store write. syncConfigs runs every
    // second while polling — rewriting prefs at that rate would
    // churn storage for nothing. A timestamp-only change counts as
    // unchanged until lastSeen has moved by [_lastSeenWriteGap].
    if (prev != null &&
        prev.familyId == next.familyId &&
        prev.address == next.address &&
        prev.label == next.label &&
        prev.role == next.role &&
        prev.transport == next.transport &&
        prev.port == next.port &&
        _lastSeenUnchanged(prev.lastSeenMs, next.lastSeenMs)) {
      return;
    }
    _known[d.key] = next;
    final save = _saveKnown;
    if (save != null) {
      unawaited(save(KnownDeviceStore.encode(_known.values.toList())));
    }
  }

  /// True when the stored lastSeen is close enough to the new one
  /// that rewriting the store buys nothing. A first sighting (stored
  /// null, new non-null) is a real change and persists.
  static bool _lastSeenUnchanged(int? prevMs, int? nextMs) {
    if (prevMs == null || nextMs == null) return prevMs == nextMs;
    return nextMs - prevMs < _lastSeenWriteGap.inMilliseconds;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _staleTimer?.cancel();
    _staleTimer = null;
    _coordinator?.stop();
    _coordinator = null;
    if (_listening) {
      try {
        _releaseListening(_onDatagram);
      } catch (_) {}
      _listening = false;
    }
    _started = false;
    super.dispose();
  }

  @override
  void notifyListeners() {
    // A dispose that lands mid-await must not let a resumed start
    // (or a late datagram) notify a disposed notifier.
    if (_disposed) return;
    super.notifyListeners();
  }
}
