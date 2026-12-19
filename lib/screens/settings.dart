import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/adaptive_baseline.dart';
import '../services/cloudflare_auto.dart';
import '../services/zmeta_pairing.dart' show zmetaParseTarget;
import '../services/build_age.dart';
import '../services/experimental_build.dart';
import '../services/experimental_sensors.dart';
import '../services/recorder.dart';
import '../services/maplibre_offline.dart';
import '../widgets/maplibre_basemap.dart';
import '../experimental/livekit/livekit_trial_tile.dart';
import '../state/app_state.dart';
import '../theme.dart';
import 'fleet_screen.dart';
import 'radios_networks_screen.dart';
import 'zmeta_join_dialog.dart';

/// Settings: detector tuning, Wi-Fi sensing, mode toggles. Radios
/// and network connections live in Sensors now (Radios & Networks).
/// Dark mode only.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.state});

  final AppState state;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _interval;
  late final TextEditingController _threshold;
  late final TextEditingController _wifiThreshold;
  late final TextEditingController _confirm;
  late final TextEditingController _window;
  late final TextEditingController _zmetaHost;
  late final TextEditingController _zmetaPort;
  late final TextEditingController _zmetaPlatform;
  late final TextEditingController _zmetaHeartbeatInterval;
  late final TextEditingController _camPort;
  late final TextEditingController _camOnvif;
  late final TextEditingController _camSnap;
  late final TextEditingController _sdrStationLat;
  late final TextEditingController _sdrStationLon;
  late final TextEditingController _sdrEnbLat;
  late final TextEditingController _sdrEnbLon;
  late final TextEditingController _sdrEnbMhz;
  late final TextEditingController _cotTakHost;
  late final TextEditingController _cotTakPort;
  late final TextEditingController _cotStaleSeconds;
  late final TextEditingController _cotPublishFloor;
  late final TextEditingController _cotCallsignPrefix;
  late final TextEditingController _cotAirTypeThreshold;
  late final TextEditingController _cotEmitterPrefix;
  late final TextEditingController _cotCoincidenceRadius;
  late final TextEditingController _trustedSources;
  late final TextEditingController _cotListenMulticastGroup;
  late final TextEditingController _cotListenMulticastPort;
  late final TextEditingController _cotListenWindowSeconds;
  late bool _simulated;
  late bool _wifiVision;
  late bool _zmetaEnabled;
  late bool _zmetaSecured;
  late bool _zmetaHeartbeatEnabled;
  late String _zmetaTransport;
  late String _zmetaIngestUrl;
  late String _zmetaIngestFp;
  late String _zmetaJoinedPlatformId;
  late bool _zmetaCloudflareAuto;
  // The transport the Cloudflare auto-path flipped FROM ('' when it
  // never flipped). A routine Settings save must carry it through, or
  // turning auto-use off later has nothing to fall back to.
  late String _zmetaPreCloudflareTransport;
  bool _cloudflareConnecting = false;
  String _seenCloudflareReason = 'not configured';
  // ZeroTier join (set by the join flow). Carried through a routine
  // save like the other join fields, or a reopened Settings screen
  // would silently drop the join.
  late String _zerotierNetworkId;
  late String _zerotierNodeId;
  late String _zerotierIp;
  late String _zerotierIpStatus;
  late bool _zerotierIpConfirmed;
  late String _zmetaTargetZt;
  bool _zerotierConnecting = false;
  String _seenZerotierReason = 'not configured';
  bool _seenZerotierDetected = false;
  late bool _cotEmitEnabled;
  late bool _cotEmitUseMulticast;
  late bool _cotListenEnabled;
  late bool _aryaosEnabled;
  late bool _sparrowEnabled;
  late bool _airspaceEnabled;
  late bool _remoteIdSentinelEnabled;
  late bool _adosEnabled;
  late final TextEditingController _adosHost;
  late bool _mayaraEnabled;
  late final TextEditingController _mayaraHost;
  final TextEditingController _adosApiKey = TextEditingController();
  final TextEditingController _arcgisApiKey = TextEditingController();
  late bool _camera;
  late final TextEditingController _friendlySerials;
  late final TextEditingController _droneEoUrl;
  late final TextEditingController _droneIrUrl;
  late final TextEditingController _droneCloudEoUrl;
  late final TextEditingController _droneCloudIrUrl;
  late bool _remoteIdEnabled;
  late bool _phoneTierEnabled;
  late bool _deviceSignaturesEnabled;
  late bool _fetchVoiceEnabled;
  late bool _fetchVoiceMuted;
  late double _fetchVoiceRate;
  late bool _fetchNotificationsEnabled;
  late String _droneStreamSource;
  late bool _autoConnectSilvusUsb;
  late bool _sdrAutoStation;
  late bool _calibDegraded;

  /// Last-seen calibration state: AppState notifies on every poll, so
  /// the listener only rebuilds when the calibration state actually
  /// changes.
  CalibrationState? _seenCalibState;
  String? _seenCalibNote;
  bool _seenTokenRejected = false;

  void _onAppStateChanged() {
    final st = widget.state;
    if (st.calibrationState != _seenCalibState ||
        st.calibrationNote != _seenCalibNote) {
      _seenCalibState = st.calibrationState;
      _seenCalibNote = st.calibrationNote;
      if (mounted) setState(() {});
    }
    // S3: the hub started rejecting the ingest token — surface the
    // re-join prompt without waiting for the operator to tap anything.
    if (st.zmetaIngestTokenRejected != _seenTokenRejected) {
      _seenTokenRejected = st.zmetaIngestTokenRejected;
      if (mounted) setState(() {});
    }
    // Cloudflare auto-path: the boot evaluation or a re-check can flip
    // the transport and the status while this screen is open — re-copy
    // them so the LINK line, the toggle, and a later save never show
    // or write back a stale value.
    if (st.settings.zmetaCloudflareAuto != _zmetaCloudflareAuto ||
        st.settings.zmetaPreCloudflareTransport !=
            _zmetaPreCloudflareTransport ||
        st.settings.zmetaTransport != _zmetaTransport ||
        st.cloudflarePathReason != _seenCloudflareReason) {
      _zmetaCloudflareAuto = st.settings.zmetaCloudflareAuto;
      _zmetaPreCloudflareTransport = st.settings.zmetaPreCloudflareTransport;
      _zmetaTransport = st.settings.zmetaTransport;
      _seenCloudflareReason = st.cloudflarePathReason;
      if (mounted) setState(() {});
    }
    // ZeroTier auto-connect: the same live-copy rule — a boot
    // evaluation or a re-check can flip the transport to 'zerotier'
    // (or change the tunnel status) while this screen is open.
    if (st.settings.zmetaTransport != _zmetaTransport ||
        st.zerotierPathReason != _seenZerotierReason ||
        st.zerotierTunnelDetected != _seenZerotierDetected) {
      _zmetaTransport = st.settings.zmetaTransport;
      _seenZerotierReason = st.zerotierPathReason;
      _seenZerotierDetected = st.zerotierTunnelDetected;
      if (mounted) setState(() {});
    }
    // Voice flags can change from outside this screen (the Fetch
    // tab's mute toggle, the persisted load on cold start) — re-copy
    // them so the switches never show a stale value.
    if (st.fetchVoiceEnabled != _fetchVoiceEnabled ||
        st.fetchVoiceMuted != _fetchVoiceMuted ||
        st.fetchVoiceRate != _fetchVoiceRate ||
        st.fetchNotificationsEnabled != _fetchNotificationsEnabled) {
      _fetchVoiceEnabled = st.fetchVoiceEnabled;
      _fetchVoiceMuted = st.fetchVoiceMuted;
      _fetchVoiceRate = st.fetchVoiceRate;
      _fetchNotificationsEnabled = st.fetchNotificationsEnabled;
      if (mounted) setState(() {});
    }
  }


  /// Settings help tile (v0.29.2): collapsed by default. Every
  /// explanatory paragraph that used to sit inline on this screen
  /// lives here instead — nothing deleted, just minimized. Rows keep
  /// at most a short one-line desc; the longer copy is below.
  bool _helpExpanded = false;
  bool _livekitEnabled = false; // EXPERIMENTAL trial, default OFF
  final _livekitUrl = TextEditingController(text: 'ws://127.0.0.1:7880');
  final _livekitToken = TextEditingController();
  final _livekitE2ee = TextEditingController();
  String _livekitNote = '';
  bool _livekitTouched = false;

  /// (Heading, full explanation) pairs for the help tile. The text
  /// is the original inline copy, verbatim.
  static const _settingsHelp = <(String, String)>[
    (
      'Radios',
      'EACH RADIO IS POLLED INDEPENDENTLY ON ITS OWN TIMER. NODE IDS ARE NAMESPACED PER DRIVER, SO MESHES NEVER COLLIDE. IN SIMULATED MODE THIS LIST IS IGNORED.'
    ),
    (
      'Detector — poll interval',
      'POLL INTERVAL IN SECONDS — THE SIM + DEFAULT FOR NEW RADIOS.'
    ),
    (
      'Detector — confirm polls',
      'CONFIRM POLLS — LOWER IS FASTER, HIGHER IS CALMER (1–5).'
    ),
    (
      'Wi-Fi sensing — dip threshold',
      'DIP THRESHOLD (DB, 3–12 — LOWER IS MORE SENSITIVE, HIGHER IS CALMER).'
    ),
    (
      'Mesh calibration',
      'GUIDED "DIAL IT IN" ROUTINE — EMPLACE NODES, KEEP THE AREA CLEAR 30–60 S, THEN NUDGE THE NAMED WORST NODE UNTIL FADE LEVELS STOP IMPROVING. SETS THE DRIFT-COMPENSATED REFERENCE ANCHORS; DETECTION ITSELF STAYS DETERMINISTIC. ONE ROUND ≈ 10 S AFTER MOVING THE NAMED NODE. STOP WHEN NO LINK IMPROVES > 1 DB ACROSS TWO ROUNDS, OR TAP DONE.'
    ),
    (
      'SDR station',
      'PASSIVE-DOPPLER GEOMETRY. CONVERTED TO FIELD-LOCAL METERS AT APPLY TIME (GPS FIELD ORIGIN WHEN SET, ELSE RELATIVE TO THE STATION). PERSISTED WITH THE OTHER SETTINGS. AUTO STATION: TAKE THE STATION POSITION FROM THIS DEVICE\'S GPS FIX — THE SDR HOST IN THE FIELD SETUP. RE-ARMS WHEN THE DEVICE MOVES >25 M; A FIX OLDER THAN 30 MIN DOES NOT ARM. THE eNB POSITION HAS NO AUTO SOURCE AND STAYS MANUAL. MANUAL STATION VALUES BELOW ARE KEPT, JUST NOT USED WHILE AUTO IS ON.'
    ),
    (
      'Simulated mode',
      'GENERATE SYNTHETIC LINK DATA — NO HARDWARE NEEDED. CLEARLY LABELED ON THE DASHBOARD.'
    ),
    (
      'Wi-Fi vision',
      'USE THIS DEVICE\'S WI-FI ADAPTER AS AN AMBIENT DISTURBANCE SENSOR. COARSE RSSI SENSING — DETECTS DISTURBANCES, CANNOT IMAGE OBJECTS.'
    ),
    (
      'Camera confirmation',
      'MOTION WEBHOOK (POST /motion) OR ONVIF EVENTS. CAMERA EVIDENCE MAY UPGRADE DISPLAYED CONFIDENCE BUT NEVER VETOES OR SUPPRESSES A DETECTION.'
    ),
    (
      'Experimental sensors',
      'SHOW SENSORS STILL IN TESTING IN THE SENSORS LIST. THEY ARE LABELLED EXPERIMENTAL WHEREVER THEY APPEAR.'
    ),
    (
      'Fetch voice alerts',
      'SPEAK FETCH TRIP ALERTS THROUGH THE EUD AUDIO OUTPUT INTO HEARING PROTECTION. DEFAULT OFF. Spoken Fetch trip alerts through the EUD audio output into hearing protection. Direction comes from GPS positions only — indoors GPS usually dies and alerts speak without direction rather than guessing. Reaches the operator carrying this EUD; whole-team distribution needs a radio bridge and is out of scope. The Fetch senses movement and presence — it never identifies anyone as an enemy, a friendly, or a civilian, and never states armed status. The operator decides what a detection is.'
    ),
    (
      'Phone-only tier',
      'WHEN ON, THE DASHBOARD SHOWS THE PHONE-ONLY BANNER — BUT ONLY WHEN NO MESH/SDR HARDWARE IS ATTACHED. MESH USERS SEE ZERO CHANGE FROM THIS DEFAULT-ON SWITCH. LABELS ARE ALWAYS PHONE-ONLY / PHONE-RANGE (TENS OF METERS, NOT AREA COVERAGE). (THIS SWITCH CONTROLS ONLY THE BANNER; HUNT IS REACHED FROM ITS OWN BUTTON AND IS NOT GATED BY THIS SWITCH.)'
    ),
    (
      'Device signature library',
      'MATCH PHONE-VISIBLE WI-FI / BLE OBSERVATIONS AGAINST A SIGNATURE CATALOG. EVERY MATCH IS A HYPOTHESIS — NOT IDENTITY. USER-ADDED ENTRIES COME FROM device_signatures.json IN THE APP DOCUMENTS DIRECTORY AND ARE LABELED USER-ADDED. DEFAULT OFF. MISSING device_signatures.json MEANS BUILT-IN ONLY — THAT IS NORMAL, NOT AN ERROR.'
    ),
    (
      'Offline map — MapLibre',
      'WITH INTERNET + GPS THE CURRENT AREA AUTO-DOWNLOADS (USGS SATELLITE + TOPO WITH HILLSHADE, ZOOM 10–16) FOR OFFLINE USE. STATUS SHOWS SAVED ONLY AFTER BOTH COMPLETE.'
    ),
    (
      'Record & replay',
      'CAPTURE RAW SAMPLES TO CSV FOR LATER REPLAY. REPLAY RUNS THE RECORDING THROUGH THE LIVE DETECTOR — TUNE THRESHOLDS, THEN REPLAY TO SEE WHAT THE NEW SETTINGS WOULD HAVE CAUGHT.'
    ),
    (
      'Emit CoT tracks',
      'PUBLISH THE FUSED TRACK AS CURSOR-ON-TARGET EVENTS. EMIT-ONLY, DEFENSIVE-ONLY — THE ONLY BYTES SENT ARE THIS MESH\'S OWN TRACK EVENTS, AND AFFILIATION IS ALWAYS UNKNOWN. DEFAULT OFF.'
    ),
    (
      'Listen for emitter tracks',
      'INGEST COT TRACKS WHOSE CALLSIGN MATCHES THE EMITTER PREFIX (RX-ONLY). SPATIAL COINCIDENCES WITH THE OUTRIDE TRACK UPGRADE CONFIDENCE ONLY — NEVER SUBTRACT, NEVER ORIGINATE A TRACK. DEFAULT OFF.'
    ),
    (
      'Drones — friendly fleet',
      'YOUR OWN AIRFRAMES, BY BATTERY-TRAY SERIAL. CONTROLLER COT (FRIENDLY AIR EVENTS ON THE LISTENER ABOVE) MAKES THEM CLASS B POSITION NODES; A SERIAL HERE LETS OUTRIDE NAME THEM AND CORROBORATE OTHER FEEDS. A MATCH CHANGES RENDERING ONLY — IT NEVER SUPPRESSES A TRACK OR AN ALERT.'
    ),
    (
      'Remote ID',
      'DECODE FAA REMOTE ID BROADCASTS (ASTM F3411) FROM BLE ADVERTISEMENTS AND WI-FI BEACONS — RECEIVE-ONLY. CIVIL DRONES ONLY: MILITARY D-MODEL AIRFRAMES (X10D) MAY BROADCAST NOTHING, SO NO CONTACT NEVER MEANS NO DRONE. DEFAULT OFF. WI-FI NAN REMOTE ID UNAVAILABLE ON STOCK ANDROID — BLE / WI-FI BEACON ONLY. BLE 5 EXTENDED ADVERTISING IS PLATFORM-DEPENDENT.'
    ),
    (
      'Drone tab streams',
      'DRONE TAB STREAMS — VIEWER-SIDE SELECTION ONLY. EO AND THERMAL ARE SEPARATE SIMULTANEOUS STREAMS FROM THE AIRCRAFT; THE TAB SWITCHES WHICH ONE YOU WATCH. THE EO STREAM IS THE PILOT’S FOCAL VIEW (WIDE/TELE IS THE PILOT’S CHOICE). OUTRIDE SENDS NOTHING TO THE AIRCRAFT.'
    ),
    (
      'ZMeta export',
      'HAVE AN INVITE CODE FROM A HUB OPERATOR? JOINING REGISTERS THIS MESH — OVER ENCRYPTED HTTPS WHEN THE HUB SUPPORTS IT (NO OTHER APP NEEDED), OR VIA WIREGUARD. EXPORT STAYS OFF UNTIL YOU ENABLE IT BELOW. SEND EACH DETECTION TO THE HUB AS OBSERVATION / INFERENCE EVENTS (EMIT-ONLY). ONE MESH = ONE PLATFORM ID — THE GATEWAY FUSES ACROSS MESHES. LINK SECURED: CONFIRM THE WIREGUARD TUNNEL TO THE GATEWAY IS ACTIVE. THE APP CANNOT VERIFY THIS ITSELF. MESH HEARTBEAT: PERIODIC "ALIVE, HERE IS THE PLATFORM" TO THE GATEWAY (SYSTEM_EVENT). FOR TEAMS ON THE MOVE. DEFAULT OFF.'
    ),
    (
      'Fleet',
      'EUDS ON THE SAME WI-FI FORM ONE FLEET WITH A 4-DIGIT PIN. NO MANUAL IP ENTRY, NO MANUAL PAIRING. A FLEET WITH A LIVE SILVUS RADIO SENSES; WITHOUT ONE IT IS A FUSION PEER.'
    ),
    (
      'Auto-connect Silvus USB',
      'WHEN A SILVUS RADIO APPEARS ON USB (172.17.97.X), VALIDATE IT AND ADD IT AUTOMATICALLY. UNPLUGGING NEVER REMOVES THE CONFIG — IT RECONNECTS ON REPLUG.'
    ),
  ];

  /// Cached replay listing: creating the Future in build() refires the
  /// disk scan on every rebuild. Refreshed when recordings change.
  late Future<List<File>> _replayFuture;

  void _refreshReplayList() {
    _replayFuture = RecordingService.listRecordings();
  }

  /// True for loopback targets, where no wire is involved.
  /// Canonical definition is [zmetaIsLocalHost] (services/zmeta_adapter.dart,
  /// imported via state/app_state.dart) — shared with the fail-closed
  /// emit path so the UI warning and the enforcement gate can never drift.
  static bool _isLocalHost(String h) => zmetaIsLocalHost(h);

  /// Separator-aware basename: recordings live under the documents dir,
  /// whose path uses '\' on Windows.
  static String _fileName(String p) {
    final i = p.lastIndexOf(RegExp(r'[/\\]'));
    return i < 0 ? p : p.substring(i + 1);
  }

  @override
  void initState() {
    super.initState();
    final s = widget.state.settings;
    _interval = TextEditingController(text: s.pollInterval.toString());
    _threshold = TextEditingController(text: s.dipThreshold.toString());
    _wifiThreshold =
        TextEditingController(text: s.wifiDipThresholdDb.toString());
    _confirm = TextEditingController(text: s.confirmPolls.toString());
    _window = TextEditingController(text: s.baselineWindow.toString());
    _zmetaHost = TextEditingController(text: s.zmetaHost);
    _zmetaPort = TextEditingController(text: s.zmetaPort.toString());
    _zmetaPlatform = TextEditingController(text: s.zmetaPlatformId);
    _zmetaTransport = s.zmetaTransport;
    _zmetaIngestUrl = s.zmetaIngestUrl;
    _zmetaIngestFp = s.zmetaIngestFp;
    _zmetaJoinedPlatformId = s.zmetaJoinedPlatformId;
    _zmetaCloudflareAuto = s.zmetaCloudflareAuto;
    _zmetaPreCloudflareTransport = s.zmetaPreCloudflareTransport;
    _zerotierNetworkId = s.zerotierNetworkId;
    _zerotierNodeId = s.zerotierNodeId;
    _zerotierIp = s.zerotierIp;
    _zerotierIpStatus = s.zerotierIpStatus;
    _zerotierIpConfirmed = s.zerotierIpConfirmed;
    _zmetaTargetZt = s.zmetaTargetZt;
    _zmetaHeartbeatInterval = TextEditingController(
        text: s.zmetaHeartbeatIntervalSec.toString());
    _simulated = s.simulatedMode;
    _zmetaEnabled = s.zmetaEnabled;
    _zmetaSecured = s.zmetaSecured;
    _zmetaHeartbeatEnabled = s.zmetaHeartbeatEnabled;
    _cotEmitEnabled = s.cotEmitEnabled;
    _cotEmitUseMulticast = s.cotEmitUseMulticast;
    _cotListenEnabled = s.cotListenEnabled;
    _aryaosEnabled = s.aryaosEnabled;
    _sparrowEnabled = s.sparrowEnabled;
    _airspaceEnabled = s.airspaceEnabled;
    _remoteIdSentinelEnabled = s.remoteIdSentinelEnabled;
    _adosEnabled = s.adosEnabled;
    _adosHost = TextEditingController(text: s.adosHost);
    _mayaraEnabled = s.mayaraEnabled;
    _mayaraHost = TextEditingController(text: s.mayaraHost);
    _autoConnectSilvusUsb = s.autoConnectSilvusUsb;
    unawaited(() async {
      final en = await LiveKitTrialConfig.enabled();
      final url = await LiveKitTrialConfig.url();
      if (!mounted || _livekitTouched) return;
      setState(() { _livekitEnabled = en; _livekitUrl.text = url; });
    }());
    _sdrAutoStation = s.sdrAutoStation;
    _cotTakHost = TextEditingController(text: s.cotTakHost);
    _cotTakPort = TextEditingController(text: s.cotTakPort.toString());
    _cotStaleSeconds =
        TextEditingController(text: s.cotStaleSeconds.toString());
    _cotPublishFloor =
        TextEditingController(text: s.cotPublishFloor.toString());
    _cotCallsignPrefix =
        TextEditingController(text: s.cotCallsignPrefix);
    _cotAirTypeThreshold =
        TextEditingController(text: s.cotAirTypeThreshold.toString());
    _cotEmitterPrefix = TextEditingController(text: s.cotEmitterPrefix);
    _trustedSources = TextEditingController(text: s.trustedSources);
    _friendlySerials = TextEditingController(text: s.friendlySerials);
    _remoteIdEnabled = s.remoteIdEnabled;
    _phoneTierEnabled = s.phoneTierEnabled;
    _deviceSignaturesEnabled = s.deviceSignaturesEnabled;
    _fetchVoiceEnabled = widget.state.fetchVoiceEnabled;
    _fetchVoiceMuted = widget.state.fetchVoiceMuted;
    _fetchVoiceRate = widget.state.fetchVoiceRate;
    _fetchNotificationsEnabled = widget.state.fetchNotificationsEnabled;
    // Key field stays blank (secure storage; blank = keep).
    _droneEoUrl = TextEditingController(text: s.droneEoUrl);
    _droneIrUrl = TextEditingController(text: s.droneIrUrl);
    _droneCloudEoUrl = TextEditingController(text: s.droneCloudEoUrl);
    _droneCloudIrUrl = TextEditingController(text: s.droneCloudIrUrl);
    _droneStreamSource = s.droneStreamSource;
    _cotCoincidenceRadius =
        TextEditingController(text: s.cotCoincidenceRadiusM.toString());
    _cotListenMulticastGroup =
        TextEditingController(text: s.cotListenMulticastGroup);
    _cotListenMulticastPort =
        TextEditingController(text: s.cotListenMulticastPort.toString());
    _cotListenWindowSeconds =
        TextEditingController(text: s.cotListenWindowSeconds.toString());
    _camera = widget.state.cameraConfirmationEnabled;
    _wifiVision = widget.state.wifiVisionEnabled;
    _calibDegraded = false;
    final cam = widget.state.cameraSettings;
    _camPort = TextEditingController(text: cam.webhookPort.toString());
    _camOnvif = TextEditingController(text: cam.onvifAddress);
    _camSnap = TextEditingController(text: cam.snapshotUrlTemplate);
    final ss = widget.state.settings;
    String lat(double? v) => v == null ? '' : v.toStringAsFixed(6);
    _sdrStationLat = TextEditingController(text: lat(ss.sdrStationLat));
    _sdrStationLon = TextEditingController(text: lat(ss.sdrStationLon));
    _sdrEnbLat = TextEditingController(text: lat(ss.sdrEnbLat));
    _sdrEnbLon = TextEditingController(text: lat(ss.sdrEnbLon));
    _sdrEnbMhz = TextEditingController(
        text: ss.sdrEnbCenterMhz == null
            ? ''
            : ss.sdrEnbCenterMhz!.toStringAsFixed(1));
    _seenCalibState = widget.state.calibrationState;
    _seenCalibNote = widget.state.calibrationNote;
    widget.state.addListener(_onAppStateChanged);
    _refreshReplayList();
  }

  @override
  void dispose() {
    _interval.dispose();
    _threshold.dispose();
    _wifiThreshold.dispose();
    _confirm.dispose();
    _window.dispose();
    _zmetaHost.dispose();
    _zmetaPort.dispose();
    _zmetaPlatform.dispose();
    _zmetaHeartbeatInterval.dispose();
    _camPort.dispose();
    _camOnvif.dispose();
    _camSnap.dispose();
    _sdrStationLat.dispose();
    _sdrStationLon.dispose();
    _sdrEnbLat.dispose();
    _sdrEnbLon.dispose();
    _sdrEnbMhz.dispose();
    _cotTakHost.dispose();
    _cotTakPort.dispose();
    _cotStaleSeconds.dispose();
    _cotPublishFloor.dispose();
    _cotCallsignPrefix.dispose();
    _cotAirTypeThreshold.dispose();
    _cotEmitterPrefix.dispose();
    _cotCoincidenceRadius.dispose();
    _trustedSources.dispose();
    _friendlySerials.dispose();
    _droneEoUrl.dispose();
    _droneIrUrl.dispose();
    _droneCloudEoUrl.dispose();
    _droneCloudIrUrl.dispose();
    _cotListenMulticastGroup.dispose();
    _cotListenMulticastPort.dispose();
    _cotListenWindowSeconds.dispose();
    _adosHost.dispose();
    _adosApiKey.dispose();
    _arcgisApiKey.dispose();
    _mayaraHost.dispose();
    widget.state.removeListener(_onAppStateChanged);
    super.dispose();
  }

  /// Parse the SDR station / eNB fields. All four coordinates blank =
  /// unconfigured (fine). The eNB pair is always required together.
  /// The station pair is required together in manual mode, but may be
  /// blank under AUTO STATION (it then comes from the phone GPS fix at
  /// apply time; any values present are still parsed and kept as the
  /// manual fallback record). Returns null when the fields are invalid.
  ({double? slat, double? slon, double elat, double elon, double? mhz})?
      _parseSdrStation() {
    final raw = [
      _sdrStationLat.text.trim(),
      _sdrStationLon.text.trim(),
      _sdrEnbLat.text.trim(),
      _sdrEnbLon.text.trim(),
    ];
    if (raw.every((v) => v.isEmpty)) {
      final mhzRaw = _sdrEnbMhz.text.trim();
      if (mhzRaw.isNotEmpty) return null; // MHz without geometry: invalid
      return null; // unconfigured — not an error
    }
    // eNB pair: both or neither (neither = unconfigured, caught by the
    // all-blank case above unless the station pair is filled).
    final enbBlank = raw[2].isEmpty && raw[3].isEmpty;
    final enbPartial = raw[2].isEmpty != raw[3].isEmpty;
    if (enbPartial) return null;
    if (enbBlank) return null; // geometry needs an eNB, auto or not
    // Station pair: both or neither; neither only valid under AUTO.
    final stBlank = raw[0].isEmpty && raw[1].isEmpty;
    final stPartial = raw[0].isEmpty != raw[1].isEmpty;
    if (stPartial) return null;
    if (stBlank && !_sdrAutoStation) return null;
    final elat = double.tryParse(raw[2]);
    final elon = double.tryParse(raw[3]);
    if (elat == null ||
        elon == null ||
        elat < -90 ||
        elat > 90 ||
        elon < -180 ||
        elon > 180) {
      return null;
    }
    double? slat, slon;
    if (!stBlank) {
      slat = double.tryParse(raw[0]);
      slon = double.tryParse(raw[1]);
      if (slat == null ||
          slon == null ||
          slat < -90 ||
          slat > 90 ||
          slon < -180 ||
          slon > 180) {
        return null;
      }
    }
    double? mhz;
    final mhzRaw = _sdrEnbMhz.text.trim();
    if (mhzRaw.isNotEmpty) {
      mhz = double.tryParse(mhzRaw);
      if (mhz == null || mhz <= 0) return null;
    }
    return (slat: slat, slon: slon, elat: elat, elon: elon, mhz: mhz);
  }

  bool _sdrStationFieldsTouched() =>
      _sdrStationLat.text.trim().isNotEmpty ||
      _sdrStationLon.text.trim().isNotEmpty ||
      _sdrEnbLat.text.trim().isNotEmpty ||
      _sdrEnbLon.text.trim().isNotEmpty ||
      _sdrEnbMhz.text.trim().isNotEmpty;

  void _save() {
    final station = _parseSdrStation();
    if (station == null && _sdrStationFieldsTouched()) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(_sdrAutoStation
                ? 'eNB COORDINATES INCOMPLETE OR INVALID — THE eNB PAIR '
                    'IS ALWAYS REQUIRED (LAT −90..90, LON −180..180); '
                    'THE STATION PAIR MAY STAY BLANK UNDER AUTO'
                : 'STATION / eNB COORDINATES INCOMPLETE OR INVALID '
                    '— FILL ALL FOUR (LAT −90..90, LON −180..180) OR LEAVE BLANK')),
      );
      return;
    }
    final s = AppSettings(
      subnet: widget.state.settings.subnet,
      pollInterval:
          (double.tryParse(_interval.text.trim()) ?? 0.25).clamp(0.1, 60.0),
      dipThreshold: (double.tryParse(_threshold.text.trim()) ??
              widget.state.settings.dipThreshold)
          .clamp(3.0, 12.0),
      wifiDipThresholdDb:
          (double.tryParse(_wifiThreshold.text.trim()) ??
                  widget.state.settings.wifiDipThresholdDb)
              .clamp(3.0, 12.0),
      confirmPolls:
          (int.tryParse(_confirm.text.trim()) ?? widget.state.settings.confirmPolls)
              .clamp(1, 5),
      baselineWindow: (int.tryParse(_window.text.trim()) ??
              widget.state.settings.baselineWindow)
          .clamp(30, 600),
      simulatedMode: _simulated,
      autoConnectSilvusUsb: _autoConnectSilvusUsb,
      zmetaEnabled: _zmetaEnabled,
      zmetaHost: _zmetaHost.text.trim().isEmpty
          ? '127.0.0.1'
          : _zmetaHost.text.trim(),
      zmetaPort:
          (int.tryParse(_zmetaPort.text.trim()) ?? 5555).clamp(1, 65535),
      zmetaPlatformId: _zmetaPlatform.text.trim().isEmpty
          ? 'outride-mesh-1'
          : _zmetaPlatform.text.trim(),
      zmetaTransport: _zmetaTransport,
      zmetaIngestUrl: _zmetaIngestUrl,
      zmetaIngestFp: _zmetaIngestFp,
      zmetaJoinedPlatformId: _zmetaJoinedPlatformId,
      zmetaCloudflareAuto: _zmetaCloudflareAuto,
      // Carry the recorded pre-flip transport through: a fresh
      // AppSettings defaults it to '', which would wipe the fallback
      // a boot auto-flip recorded (review fix 1).
      zmetaPreCloudflareTransport: _zmetaPreCloudflareTransport,
      zerotierNetworkId: _zerotierNetworkId,
      zerotierNodeId: _zerotierNodeId,
      zerotierIp: _zerotierIp,
      zerotierIpStatus: _zerotierIpStatus,
      zerotierIpConfirmed: _zerotierIpConfirmed,
      zmetaTargetZt: _zmetaTargetZt,
      zmetaSecured: _zmetaSecured,
      zmetaHeartbeatEnabled: _zmetaHeartbeatEnabled,
      zmetaHeartbeatIntervalSec:
          (int.tryParse(_zmetaHeartbeatInterval.text.trim()) ?? 60)
              .clamp(15, 600),
      cotEmitEnabled: _cotEmitEnabled,
      cotEmitUseMulticast: _cotEmitUseMulticast,
      cotTakHost: _cotTakHost.text.trim(),
      cotTakPort:
          (int.tryParse(_cotTakPort.text.trim()) ?? 8087).clamp(1, 65535),
      cotStaleSeconds:
          (int.tryParse(_cotStaleSeconds.text.trim()) ?? 30).clamp(5, 300),
      cotPublishFloor: (double.tryParse(_cotPublishFloor.text.trim()) ??
              0.3)
          .clamp(0.0, 1.0),
      // Emit callsign prefix: non-empty, no whitespace — invalid
      // input falls back to the OUTRIDE- default.
      cotCallsignPrefix: () {
        final v = _cotCallsignPrefix.text.trim();
        return (v.isEmpty || RegExp(r'\s').hasMatch(v)) ? 'OUTRIDE-' : v;
      }(),
      cotAirTypeThreshold:
          (double.tryParse(_cotAirTypeThreshold.text.trim()) ?? 0.5)
              .clamp(0.0, 1.0),
      cotListenEnabled: _cotListenEnabled,
      aryaosEnabled: _aryaosEnabled,
      sparrowEnabled: _sparrowEnabled,
      airspaceEnabled: _airspaceEnabled,
      remoteIdSentinelEnabled: _remoteIdSentinelEnabled,
      adosEnabled: _adosEnabled,
      adosHost: _adosHost.text.trim(),
      mayaraEnabled: _mayaraEnabled,
      mayaraHost: _mayaraHost.text.trim(),
      cotListenMulticastGroup: _cotListenMulticastGroup.text.trim().isEmpty
          ? '239.2.3.1'
          : _cotListenMulticastGroup.text.trim(),
      cotListenMulticastPort:
          (int.tryParse(_cotListenMulticastPort.text.trim()) ?? 6969)
              .clamp(1, 65535),
      cotListenWindowSeconds:
          (int.tryParse(_cotListenWindowSeconds.text.trim()) ?? 60)
              .clamp(10, 600),
      trustedSources: _trustedSources.text.trim(),
      cotEmitterPrefix: _cotEmitterPrefix.text.trim().isEmpty
          ? 'PREDATOR-'
          : _cotEmitterPrefix.text.trim(),
      friendlySerials: _friendlySerials.text,
      remoteIdEnabled: _remoteIdEnabled,
      phoneTierEnabled: _phoneTierEnabled,
      deviceSignaturesEnabled: _deviceSignaturesEnabled,
      arcgisApiKey: _arcgisApiKey.text.trim(),
      droneEoUrl: _droneEoUrl.text.trim().isEmpty
          ? 'rtsp://192.168.42.10:5554/subject'
          : _droneEoUrl.text.trim(),
      droneIrUrl: _droneIrUrl.text.trim().isEmpty
          ? 'rtsp://192.168.42.10:6554/infrared'
          : _droneIrUrl.text.trim(),
      droneCloudEoUrl: _droneCloudEoUrl.text.trim(),
      droneCloudIrUrl: _droneCloudIrUrl.text.trim(),
      droneStreamSource: _droneStreamSource,
      cotCoincidenceRadiusM: (double.tryParse(
                  _cotCoincidenceRadius.text.trim()) ??
              50.0)
          .clamp(5.0, 500.0),
      // Under AUTO, a blank station pair means "no manual values
      // typed", NOT "delete the fallback" — the AUTO copy promises
      // the manual values are kept. Preserve the saved pair whenever
      // this save carries a real geometry (station != null); a fully
      // blank save (station == null) still clears everything.
      sdrStationLat: station == null
          ? null
          : (station.slat ??
              (_sdrAutoStation ? widget.state.settings.sdrStationLat : null)),
      sdrStationLon: station == null
          ? null
          : (station.slon ??
              (_sdrAutoStation ? widget.state.settings.sdrStationLon : null)),
      sdrEnbLat: station?.elat,
      sdrEnbLon: station?.elon,
      sdrEnbCenterMhz: station?.mhz,
      sdrAutoStation: _sdrAutoStation,
    );
    widget.state.applySettings(s);
    if (_adosApiKey.text.trim().isNotEmpty) {
      unawaited(widget.state.setAdosApiKey(_adosApiKey.text));
      _adosApiKey.clear();
    }
    final cam = widget.state.cameraSettings;
    cam.webhookPort =
        (int.tryParse(_camPort.text.trim()) ?? 49162).clamp(1024, 65535);
    cam.onvifAddress = _camOnvif.text.trim();
    cam.snapshotUrlTemplate = _camSnap.text.trim();
    unawaited(widget.state.saveCameraSettings(cam));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Settings applied')),
    );
  }

  /// Runs the ZMeta invite-code join flow. On success the transport is
  /// stored (HTTPS ingest URL or WireGuard UDP target), but export is
  /// NOT enabled — the operator still toggles it on explicitly.
  Future<void> _joinNetwork() async {
    final current = _zmetaPlatform.text.trim();
    final result = await showDialog<ZmetaJoinResult>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => ZmetaJoinDialog(
        initialPlatformId: current.isEmpty ? 'outride-mesh-1' : current,
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _zmetaPlatform.text = result.platformId;
      _zmetaJoinedPlatformId = result.platformId;
      _zmetaTransport = result.linkMode;
      if (result.linkMode == 'zerotier') {
        // ZeroTier: host/port come from the hub's ZT target
        // (10.99.1.1:5555). The ingest URL/fp the redeem returned are
        // KEPT (not cleared) — the Cloudflare auto-path can use them
        // as a fallback if the tunnel is down.
        final ztTarget = zmetaParseTarget(result.zmetaTargetZt);
        if (ztTarget != null) {
          _zmetaHost.text = ztTarget.host;
          _zmetaPort.text = ztTarget.port.toString();
        }
        _zerotierNetworkId = result.zerotierNetworkId;
        _zerotierNodeId = result.zerotierNodeId;
        _zerotierIp = result.zerotierIp;
        _zerotierIpStatus = result.zerotierIpStatus;
        _zerotierIpConfirmed = result.zerotierIpConfirmed;
        _zmetaTargetZt = result.zmetaTargetZt;
        _zmetaIngestUrl = result.ingestUrl;
        _zmetaIngestFp = result.ingestFp;
      } else if (result.linkMode == 'https') {
        // HTTPS ingest: the URL + secure-storage token are the link.
        // Leave the manual UDP host/port fields untouched.
        _zmetaIngestUrl = result.ingestUrl;
        _zmetaIngestFp = result.ingestFp;
        // A fresh HTTPS join replaces any earlier ZeroTier join — a
        // stale ZT record must never linger and auto-connect later.
        _zerotierNetworkId = '';
        _zerotierNodeId = '';
        _zerotierIp = '';
        _zerotierIpStatus = '';
        _zerotierIpConfirmed = false;
        _zmetaTargetZt = '';
      } else {
        if (result.zmetaHost.isNotEmpty && result.zmetaPort > 0) {
          _zmetaHost.text = result.zmetaHost;
          _zmetaPort.text = result.zmetaPort.toString();
        }
        _zmetaIngestUrl = '';
        _zmetaIngestFp = '';
        _zerotierNetworkId = '';
        _zerotierNodeId = '';
        _zerotierIp = '';
        _zerotierIpStatus = '';
        _zerotierIpConfirmed = false;
        _zmetaTargetZt = '';
      }
    });
    _save();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(result.linkMode == 'zerotier'
              ? 'JOINED OVER ZEROTIER — ACTIVATE THE TUNNEL IN THE '
                  'ZEROTIER APP. EXPORT STAYS OFF UNTIL YOU ENABLE IT.'
              : result.linkMode == 'https'
                  ? 'JOINED OVER HTTPS — NO OTHER APP NEEDED. EXPORT STAYS OFF '
                      'UNTIL YOU ENABLE IT.'
                  : (result.zmetaHost.isNotEmpty
                      ? 'JOINED — GATEWAY TARGET SET. EXPORT STAYS OFF '
                          'UNTIL YOU ENABLE IT.'
                      : 'JOINED — NO GATEWAY TARGET RECEIVED; SET HOST/PORT '
                          'MANUALLY. EXPORT STAYS OFF UNTIL YOU ENABLE IT.')),
        ),
      );
    }
  }



  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        // EXPERIMENTAL BUILD — UNTESTED (branch-only, non-dismissible,
        // always at the top, never gated by the Experimental sensors
        // toggle below). v0.32.0 is the version under development,
        // not the live release.
        if (kIsExperimentalBuild) ...[
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: OutrideColors.amber.withAlpha(30),
              border: Border.all(
                  color: OutrideColors.amber.withAlpha(128)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'EXPERIMENTAL BUILD — UNTESTED',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.8,
                    color: OutrideColors.amber,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'Outride $kExperimentalVersion. This build contains '
                  'measurement benches that have not been validated on '
                  'real data. It is not the live release. Bench results '
                  'here are measurements, not capabilities. Do not use '
                  'this build for live operations. The live release is '
                  'v$kExperimentalBaseVersion.',
                  style: OutrideType.section(12)
                      .copyWith(height: 1.5),
                ),
                const SizedBox(height: 6),
                Text(
                  'Based on Outride v$kExperimentalBaseVersion, cut '
                  '${buildDate.year}-${buildDate.month.toString().padLeft(2, '0')}-${buildDate.day.toString().padLeft(2, '0')}. '
                  'Feed server: ${widget.state.feedServerStatus}.',
                  style: OutrideType.section(11).copyWith(
                      color: OutrideColors.muted, height: 1.5),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        _section('Radios & networks', [
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading:
                const Icon(Icons.router, color: OutrideColors.purple),
            title: Text('RADIOS & NETWORKS',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
                'RADIOS AND NETWORK CONNECTIONS NOW LIVE IN SENSORS.',
                style: OutrideType.section(10)),
            trailing: const Icon(Icons.chevron_right,
                color: OutrideColors.faint, size: 20),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) =>
                    RadiosNetworksScreen(state: widget.state),
              ),
            ),
          ),
        ]),
        _section('Detector', [
          _field(_interval, 'Poll interval (seconds)', 'e.g. 0.25',
              numeric: true),
          const SizedBox(height: 10),
          _field(_threshold, 'Dip threshold (radio units, est.)', 'e.g. 6.0',
              numeric: true),
          const SizedBox(height: 10),
          _field(_confirm, 'Confirm polls (1–5)',
              'e.g. 2',
              numeric: true),
          const SizedBox(height: 10),
          _field(_window, 'Baseline window (polls)', 'e.g. 60', numeric: true),
        ]),
        _section('Mesh calibration', _calibrationBody()),
        _section('SDR station', _sdrStationBody()),
        _section('Wi-Fi sensing', [
          _field(
              _wifiThreshold,
              'Dip threshold (dB, 3–12)',
              'e.g. 6.0',
              numeric: true),
        ]),
        _section('Mode', [
          SwitchListTile(
            title: Text('SIMULATED MODE', style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              // v0.29.7: the web sim always runs simulated — the switch
              // is disabled there with the reason shown, rather than
              // hidden, so a web visitor is never left wondering
              // where it went. The state layer (applySettings) forces
              // it too, so no UI path can unlock it. EXPERIMENTAL
              // EXCEPTION: the experimental web build is a live-feed
              // client, default LIVE — its toggle stays enabled.
              (widget.state.isWeb && !kIsExperimentalBuild)
                  ? 'THE WEB SIM ALWAYS RUNS SIMULATED.'
                  : 'GENERATE SYNTHETIC LINK DATA — NO HARDWARE NEEDED.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _simulated,
            onChanged: (widget.state.isWeb && !kIsExperimentalBuild)
                ? null
                : (v) => setState(() => _simulated = v),
          ),
          SwitchListTile(
            title: Text('WI-FI VISION', style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'USE THIS DEVICE\'S WI-FI ADAPTER AS AN AMBIENT SENSOR.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _wifiVision,
            onChanged: (v) {
              setState(() => _wifiVision = v);
              widget.state.toggleWifiVision(v);
            },
          ),
          SwitchListTile(
            title: Text('CAMERA CONFIRMATION (UPGRADE)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'MOTION WEBHOOK OR ONVIF EVENTS — MAY UPGRADE CONFIDENCE, NEVER VETOES.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _camera,
            onChanged: (v) {
              setState(() => _camera = v);
              widget.state.toggleCameraConfirmation(v);
            },
          ),
          if (_camera) ...[
            const SizedBox(height: 10),
            _field(_camPort, 'Motion webhook port', 'e.g. 49162',
                numeric: true),
            const SizedBox(height: 10),
            _field(_camOnvif, 'ONVIF address (optional)',
                'e.g. 192.168.1.50:80'),
            const SizedBox(height: 10),
            _field(_camSnap, 'Snapshot URL template (optional)',
                'e.g. http://192.168.1.50/shot.jpg'),
          ],
        ]),
        // Sensors list filter: experimental instruments (Fetch,
        // Spectrum) stay hidden until the operator opts in here.
        // The choice is UI-only and lives in the ExperimentalSensors
        // service, not in AppState — it never touches sensing.
        _section('Sensors', [
          ListenableBuilder(
            listenable: experimentalSensors,
            builder: (context, _) => SwitchListTile(
              title: Text('EXPERIMENTAL SENSORS',
                  style: OutrideType.rowValue(OutrideColors.onDark)),
              subtitle: Text(
                'SHOW SENSORS STILL IN TESTING IN THE SENSORS LIST.',
                style: OutrideType.section(10).copyWith(height: 1.6),
              ),
              value: experimentalSensors.shown,
              onChanged: (v) => unawaited(experimentalSensors.set(v)),
            ),
          ),
        ]),
        _section('Fetch voice alerts — EXPERIMENTAL', [
          SwitchListTile(
            title: Text('FETCH VOICE ALERTS',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'SPEAK FETCH TRIP ALERTS THROUGH EUD AUDIO. DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _fetchVoiceEnabled,
            onChanged: (v) {
              setState(() => _fetchVoiceEnabled = v);
              unawaited(widget.state.setFetchVoiceEnabled(v));
            },
          ),
          SwitchListTile(
            title: Text('MUTE',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'SILENCE VOICE ALERTS WITHOUT TURNING THE FEATURE OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _fetchVoiceMuted,
            onChanged: (v) {
              setState(() => _fetchVoiceMuted = v);
              unawaited(widget.state.setFetchVoiceMuted(v));
            },
          ),
          const SizedBox(height: 6),
          Text('SPEECH RATE — ${_fetchVoiceRate.toStringAsFixed(2)}',
              style: OutrideType.rowLabel()),
          Slider(
            value: _fetchVoiceRate,
            min: 0.1,
            max: 1.0,
            divisions: 18,
            label: _fetchVoiceRate.toStringAsFixed(2),
            onChanged: (v) {
              setState(() => _fetchVoiceRate = v);
              unawaited(widget.state.setFetchVoiceRate(v));
            },
          ),
          const SizedBox(height: 6),
          ElevatedButton(
            onPressed: (_fetchVoiceEnabled && !_fetchVoiceMuted)
                ? () => widget.state.speakFetchVoiceTest()
                : null,
            child: const Text('Test voice'),
          ),
        ]),
        _section('Fetch trip notifications — EXPERIMENTAL', [
          SwitchListTile(
            title: Text('FETCH TRIP NOTIFICATIONS',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              defaultTargetPlatform == TargetPlatform.android
                  ? 'POST A LOCAL NOTIFICATION WHEN A FETCH TRIP CONFIRMS, BESIDE THE VOICE ALERT. TURNING ON ASKS FOR THE NOTIFICATION PERMISSION. DEFAULT OFF.'
                  : 'ANDROID ONLY IN THIS BUILD — NOTIFICATIONS DO NOT POST ON THIS PLATFORM.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _fetchNotificationsEnabled,
            // Off-Android the switch is disabled: the notifier is an
            // explicit no-op there (see tripwire_notifications.dart),
            // so there is nothing to turn on.
            onChanged: defaultTargetPlatform == TargetPlatform.android
                ? (v) async {
                    await widget.state.setFetchNotificationsEnabled(v);
                    if (mounted) {
                      setState(() => _fetchNotificationsEnabled =
                          widget.state.fetchNotificationsEnabled);
                    }
                  }
                : null,
          ),
        ]),
        _section('Phone tier, signatures & offline maps', [
          SwitchListTile(
            title: Text('PHONE-ONLY TIER',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'SHOWS THE PHONE-ONLY BANNER ONLY WHEN NO MESH/SDR HARDWARE IS ATTACHED.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _phoneTierEnabled,
            onChanged: (v) => setState(() => _phoneTierEnabled = v),
          ),
          SwitchListTile(
            title: Text('DEVICE SIGNATURE LIBRARY',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'MATCH WI-FI / BLE OBSERVATIONS AGAINST A SIGNATURE CATALOG. EVERY MATCH IS A HYPOTHESIS — NOT IDENTITY.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _deviceSignaturesEnabled,
            onChanged: (v) =>
                setState(() => _deviceSignaturesEnabled = v),
          ),
          const SizedBox(height: 10),
          ValueListenableBuilder<BasemapKind>(
            valueListenable: basemapKind,
            builder: (context, kind, _) => SegmentedButton<BasemapKind>(
              segments: const [
                ButtonSegment(value: BasemapKind.satellite, label: Text('SATELLITE')),
                ButtonSegment(value: BasemapKind.topo, label: Text('TOPO')),
              ],
              selected: {kind},
              onSelectionChanged: (v) => basemapKind.value = v.first,
            ),
          ),
          const SizedBox(height: 4),
          Text('MAPLIBRE · USGS IMAGERY / USGS TOPO + HILLSHADE (DEM). '
              'CURRENT AREA AUTO-DOWNLOADS FOR OFFLINE USE WHEN ONLINE.',
              style: OutrideType.section(10).copyWith(height: 1.6)),
          const SizedBox(height: 10),
          TextField(
            controller: _arcgisApiKey,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'ARCGIS API KEY (OPTIONAL, OFF BY DEFAULT)',
              helperText: 'Optional: elevation/geocoding/routing only. '
                  'Map is MapLibre + USGS, no key needed.',
            ),
          ),
          const SizedBox(height: 10),
          ArcGisToolsPanel(state: widget.state),
          const SizedBox(height: 10),
          Text(
            'CATALOG: ${widget.state.deviceSignatures.builtIn.length} '
            'BUILT-IN + '
            '${widget.state.deviceSignatures.userSignatures.length} '
            'USER-ADDED = '
            '${widget.state.deviceSignatures.merged.length} MERGED. '
            'MISSING device_signatures.json MEANS BUILT-IN ONLY — '
            'THAT IS NORMAL, NOT AN ERROR.',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          if (widget.state.deviceSignatureWarnings.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final w in widget.state.deviceSignatureWarnings)
              Text(
                'SIGNATURE WARNING: ${w.toUpperCase()}',
                style: OutrideType.section(10).copyWith(
                  height: 1.6,
                  color: OutrideColors.orange,
                ),
              ),
          ],
          const SizedBox(height: 10),
          OutlinedButton(
            onPressed: () async {
              await widget.state.loadUserSignatures();
              if (mounted) setState(() {});
            },
            child: const Text('RELOAD USER SIGNATURES'),
          ),
        ]),
        _section('Offline map — MapLibre', [
          ValueListenableBuilder<MapOfflineState>(
            valueListenable: MapLibreOffline.instance.state,
            builder: (context, st, _) => Text(
              MapLibreOffline.instance.label,
              style: OutrideType.rowValue(st == MapOfflineState.saved ? OutrideColors.green : st == MapOfflineState.failed ? OutrideColors.red : OutrideColors.muted),
            ),
          ),
        ]),
        _section('Record & replay', [
          _recordRow(),
          const SizedBox(height: 10),
          _replayList(),
        ]),
        _section('Output — CoT', [
          SwitchListTile(
            title: Text('EMIT COT TRACKS',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'PUBLISH THE FUSED TRACK AS CURSOR-ON-TARGET EVENTS. EMIT-ONLY, DEFENSIVE-ONLY. DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _cotEmitEnabled,
            onChanged: (v) {
              setState(() => _cotEmitEnabled = v);
              unawaited(widget.state.setCotEmitEnabled(v));
            },
          ),
          if (_cotEmitEnabled) ...[
            const SizedBox(height: 10),
            DropdownButtonFormField<bool>(
              initialValue: _cotEmitUseMulticast,
              dropdownColor: OutrideColors.surface2,
              style: OutrideType.rowValue(OutrideColors.onDark),
              decoration:
                  const InputDecoration(labelText: 'DESTINATION'),
              items: [
                DropdownMenuItem(
                    value: true,
                    child: Text(
                        'MULTICAST ${widget.state.settings.cotMulticastGroup}:'
                        '${widget.state.settings.cotMulticastPort}')),
                const DropdownMenuItem(
                    value: false, child: Text('TAK SERVER')),
              ],
              onChanged: (v) {
                setState(() => _cotEmitUseMulticast = v ?? true);
                unawaited(
                    widget.state.setCotEmitUseMulticast(v ?? true));
              },
            ),
            if (!_cotEmitUseMulticast) ...[
              const SizedBox(height: 10),
              _field(_cotTakHost, 'TAK server host', 'e.g. 192.168.1.10'),
              const SizedBox(height: 10),
              _field(_cotTakPort, 'TAK server port', 'e.g. 8087 (plaintext TCP; 8089 is TLS)',
                  numeric: true),
            ],
            const SizedBox(height: 10),
            _field(_cotStaleSeconds, 'Stale window (seconds)',
                'e.g. 30 (5–300)',
                numeric: true),
            const SizedBox(height: 10),
            _field(_cotPublishFloor, 'Publish floor (0–1 confidence)',
                'e.g. 0.3',
                numeric: true),
            const SizedBox(height: 10),
            _field(_cotCallsignPrefix, 'Track callsign prefix',
                'e.g. OUTRIDE- (no spaces)'),
            const SizedBox(height: 10),
            _field(_cotAirTypeThreshold, 'Air type threshold (0–1)',
                'e.g. 0.5 — air-type guess ≥ this → a-u-A',
                numeric: true),
          ],
          SwitchListTile(
            title: Text('LISTEN FOR EMITTER TRACKS',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'INGEST COT TRACKS MATCHING THE EMITTER PREFIX (RX-ONLY). DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _cotListenEnabled,
            onChanged: (v) {
              setState(() => _cotListenEnabled = v);
              unawaited(widget.state.setCotListenEnabled(v));
            },
          ),
          if (_cotListenEnabled || _aryaosEnabled) ...[
            const SizedBox(height: 10),
            Text(
              'RX-ONLY — LISTENS ON '
              '${widget.state.settings.cotListenMulticastGroup}:'
              '${widget.state.settings.cotListenMulticastPort}',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            const SizedBox(height: 10),
            _field(_cotListenMulticastGroup, 'Listen multicast group',
                'e.g. 239.2.3.1'),
            const SizedBox(height: 10),
            _field(_cotListenMulticastPort, 'Listen multicast port',
                'e.g. 6969',
                numeric: true),
            const SizedBox(height: 10),
            _field(_cotListenWindowSeconds, 'Observation window (seconds)',
                'e.g. 60 (10–600)',
                numeric: true),
            const SizedBox(height: 10),
            _field(_cotEmitterPrefix, 'Emitter callsign prefix',
                'e.g. PREDATOR-'),
            const SizedBox(height: 10),
            _field(_trustedSources,
                'Trusted sender IPs (node UDP + CoT; blank = any)',
                'e.g. 192.168.4.1, 192.168.4.2'),
            const SizedBox(height: 10),
            _field(_cotCoincidenceRadius, 'Coincidence radius (meters)',
                'e.g. 50 (5–500)',
                numeric: true),
          ],
          SwitchListTile(
            title: Text('ARYAOS COOPERATIVE TRACKS (EXPERIMENTAL)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'ADS-B / AIS / REMOTE ID / DRONEID TRACKS FROM AN '
              'ARYAOS GATEWAY, AS COT ON THE LISTEN GROUP ABOVE '
              '(RX-ONLY). COOPERATIVE BROADCASTS ONLY — AN '
              'RF-SILENT DRONE EMITS NONE OF THESE. CORROBORATION '
              'ONLY, NEVER A DETECTION. DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _aryaosEnabled,
            onChanged: (v) {
              setState(() => _aryaosEnabled = v);
              unawaited(widget.state.setAryaosEnabled(v));
            },
          ),
          SwitchListTile(
            title: Text('SPARROW DRONEID TRACKS (EXPERIMENTAL)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'REMOTE ID / DJI DRONEID TRACKS A SPARROW RECEIVER '
              'REPUBLISHES AS COT ON THE LISTEN GROUP (RX-ONLY). '
              'ENABLE TAK MULTICAST OUTPUT IN DRONEID SETTINGS. '
              'COOPERATIVE BROADCASTS ONLY — CORROBORATION ONLY, '
              'NEVER A DETECTION. DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _sparrowEnabled,
            onChanged: (v) {
              setState(() => _sparrowEnabled = v);
              unawaited(widget.state.setSparrowEnabled(v));
            },
          ),
          SwitchListTile(
            title: Text('AIRSPACE REMOTE ID DONGLE (EXPERIMENTAL)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'COOPERATIVE TRACKS FROM THE AIRSPACE SERIAL BRIDGE '
              'ON UDP 49160 (RX-ONLY). BROADCASTS ONLY — AN '
              'RF-SILENT DRONE EMITS NONE. CORROBORATION ONLY. '
              'DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _airspaceEnabled,
            onChanged: (v) {
              setState(() => _airspaceEnabled = v);
              unawaited(widget.state.setAirspaceEnabled(v));
            },
          ),
          SwitchListTile(
            title: Text('REMOTE ID SENTINEL GRADING (EXPERIMENTAL)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'COOPERATIVE TRACKS + ADVISORY SPOOF GRADING FROM '
              'THE REMOTEID-SENTINEL SIDECAR BRIDGE ON UDP 49160. '
              'FLAGGED CLAIMS EARN NO CORROBORATION; NOTHING IS '
              'DOWNGRADED. DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _remoteIdSentinelEnabled,
            onChanged: (v) {
              setState(() => _remoteIdSentinelEnabled = v);
              unawaited(
                  widget.state.setRemoteIdSentinelEnabled(v));
            },
          ),
          SwitchListTile(
            title: Text('ALTNAUTICA ADOS (EXPERIMENTAL)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'READ-ONLY HTTP POLL OF ADOS TELEMETRY + VISION '
              'DETECTIONS (GET ONLY — OUTRIDE NEVER TASKS THE '
              'DRONE). CORROBORATION ONLY. THE PAIRING KEY IS '
              'COMMAND-CAPABLE UPSTREAM; STORED IN SECURE STORAGE, '
              'SENT OVER PLAIN HTTP ON THE LAN. DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _adosEnabled,
            onChanged: (v) {
              setState(() => _adosEnabled = v);
              unawaited(widget.state.setAdosEnabled(v));
            },
          ),
          if (_adosEnabled) ...[
            const SizedBox(height: 10),
            _field(_adosHost, 'ADOS host (host or host:port)',
                'e.g. 192.168.4.1:8080'),
            const SizedBox(height: 10),
            TextField(
              controller: _adosApiKey,
              obscureText: true,
              style: OutrideType.rowValue(OutrideColors.onDark),
              decoration: const InputDecoration(
                labelText: 'ADOS PAIRING KEY (SECURE STORAGE)',
                hintText: 'paste key + Enter; empty + Enter deletes',
              ),
              onSubmitted: (v) {
                unawaited(widget.state.setAdosApiKey(v));
                _adosApiKey.clear();
              },
            ),
          ],
          SwitchListTile(
            title: Text('MAYARA MARINE RADAR (EXPERIMENTAL)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'READ-ONLY HTTP POLL OF MAYARA ARPA TARGETS '
              '(GET ONLY — OUTRIDE NEVER CONTROLS OR TRANSMITS '
              'THROUGH THE RADAR). CORROBORATION ONLY; A TRACK '
              'WITH NO MATCHING AIS IDENTITY IS A DARK CANDIDATE, '
              'NOT AN IDENTIFICATION. NEEDS MAYARA-SERVER '
              '(--targets arpa) + A SUPPORTED MARINE RADAR. '
              'SIMULATED MODE SYNTHESIZES LABELED TRACKS. '
              'DEFAULT OFF. NOT HARDWARE-VERIFIED.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _mayaraEnabled,
            onChanged: (v) {
              setState(() => _mayaraEnabled = v);
              unawaited(widget.state.setMayaraEnabled(v));
            },
          ),
          if (_mayaraEnabled) ...[
            const SizedBox(height: 10),
            _field(_mayaraHost, 'Mayara host (host or host:port)',
                'e.g. 192.168.1.20:6502'),
          ],
        ]),
        _section('Drones — friendly fleet & Remote ID', [
          TextField(
            controller: _friendlySerials,
            minLines: 2,
            maxLines: 5,
            style: OutrideType.rowValue(OutrideColors.onDark),
            decoration: const InputDecoration(
              labelText: 'FRIENDLY SERIALS — ONE PER LINE',
              hintText: 'SERIAL[, CALLSIGN[, A|B]] — e.g. '
                  '1581F5FHJ229R00N3K7P, VIPER-1',
            ),
          ),
          const SizedBox(height: 10),
          SwitchListTile(
            title: Text('REMOTE ID RECEIVER',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'DECODE FAA REMOTE ID BROADCASTS (ASTM F3411) — '
              'RECEIVE-ONLY. DEFAULT OFF.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _remoteIdEnabled,
            onChanged: (v) {
              setState(() => _remoteIdEnabled = v);
              unawaited(widget.state.setRemoteIdEnabled(v));
            },
          ),
          const SizedBox(height: 10),
          _field(_droneEoUrl, 'EO stream URL (local link)',
              'rtsp://192.168.42.10:5554/subject'),
          const SizedBox(height: 10),
          _field(_droneIrUrl, 'Thermal stream URL (local link)',
              'rtsp://192.168.42.10:6554/infrared'),
          const SizedBox(height: 10),
          _field(_droneCloudEoUrl, 'EO stream URL (cloud)',
              'announced by the Skydio Cloud webhook, if used'),
          const SizedBox(height: 10),
          _field(_droneCloudIrUrl, 'Thermal stream URL (cloud)',
              'announced by the Skydio Cloud webhook, if used'),
          const SizedBox(height: 10),
          Row(children: [
            Text('STREAM SOURCE',
                style: OutrideType.section(10).copyWith(height: 1.6)),
            const SizedBox(width: 12),
            // Expanded + isExpanded: without them the button sizes
            // itself to its widest item ('LOCAL LINK') and the Row
            // overflows by 25 px at 360 px (same root cause as the
            // Radios driver dropdown, fixed 2026-11-23).
            Expanded(
              child: DropdownButton<String>(
                value: _droneStreamSource,
                isExpanded: true,
                dropdownColor: OutrideColors.surface2,
                style: OutrideType.rowValue(OutrideColors.onDark),
                items: const [
                  DropdownMenuItem(
                      value: 'local', child: Text('LOCAL LINK')),
                  DropdownMenuItem(value: 'cloud', child: Text('CLOUD')),
                ],
                onChanged: (v) =>
                    setState(() => _droneStreamSource = v ?? 'local'),
              ),
            ),
          ]),
        ]),
        _section('ZMeta export', [
          OutlinedButton.icon(
            icon: const Icon(Icons.link, color: OutrideColors.purple),
            label: Text('JOIN NETWORK…',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            onPressed: _joinNetwork,
          ),
          const SizedBox(height: 4),
          Text(
            'HAVE AN INVITE CODE? JOINING REGISTERS THIS MESH. EXPORT STAYS OFF UNTIL YOU ENABLE IT.',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          // Cloudflare auto-path status: live from AppState, so a boot
          // evaluation or re-check updates it without reopening this
          // screen. The toggle and manual button only appear once a
          // Cloudflare-mode ingest URL is stored (invite-code join).
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'CLOUDFLARE PATH: ${widget.state.cloudflarePathReason.toUpperCase()}',
              style: OutrideType.section(10).copyWith(
                  height: 1.6,
                  color: widget.state.cloudflarePathActive
                      ? OutrideColors.green
                      : widget.state.cloudflarePathReason == 'offline'
                          ? OutrideColors.amber
                          : OutrideColors.muted),
            ),
          ),
          if (isCloudflareIngestUrl(_zmetaIngestUrl, _zmetaIngestFp))
            SwitchListTile(
              title: Text('CLOUDFLARE AUTO-PATH',
                  style: OutrideType.rowValue(OutrideColors.onDark)),
              subtitle: Text(
                'WHEN THE HUB IS UP, SWITCH TO IT AUTOMATICALLY. TURN OFF TO STAY ON THE CURRENT LINK — YOU CAN STILL CONNECT BY HAND BELOW.',
                style: OutrideType.section(10).copyWith(height: 1.6),
              ),
              value: _zmetaCloudflareAuto,
              onChanged: (v) {
                setState(() => _zmetaCloudflareAuto = v);
                unawaited(widget.state.setCloudflareAuto(v));
              },
            ),
          if (isCloudflareIngestUrl(_zmetaIngestUrl, _zmetaIngestFp) &&
              _zmetaTransport != 'https' &&
              _zmetaTransport != 'wireguard')
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: OutlinedButton.icon(
                icon: const Icon(Icons.cloud_upload,
                    color: OutrideColors.purple),
                label: Text(
                    _cloudflareConnecting
                        ? 'CONNECTING…'
                        : 'CONNECT VIA CLOUDFLARE',
                    style: OutrideType.rowValue(OutrideColors.onDark)),
                onPressed: _cloudflareConnecting
                    ? null
                    : () {
                        setState(() => _cloudflareConnecting = true);
                        widget.state
                            .connectCloudflarePathManually()
                            .whenComplete(() {
                          if (mounted) {
                            setState(() => _cloudflareConnecting = false);
                          }
                        });
                      },
              ),
            ),
          // ZeroTier status: live from AppState, like the Cloudflare
          // line above. Only shown once a ZeroTier join is stored —
          // operators who never use it see no extra noise. The manual
          // button appears when the tunnel is up but the transport is
          // still on something else (the auto-eval already flipped it
          // when the tunnel came up; this is the by-hand path).
          if (_zerotierNetworkId.isNotEmpty || _zmetaTargetZt.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'ZEROTIER: ${widget.state.zerotierPathReason.toUpperCase()}',
                style: OutrideType.section(10).copyWith(
                    height: 1.6,
                    color: widget.state.zerotierPathActive
                        ? OutrideColors.green
                        : widget.state.zerotierPathReason == 'down'
                            ? OutrideColors.amber
                            : OutrideColors.muted),
              ),
            ),
          if ((_zerotierNetworkId.isNotEmpty || _zmetaTargetZt.isNotEmpty) &&
              widget.state.zerotierTunnelDetected &&
              _zmetaTransport != 'zerotier')
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: OutlinedButton.icon(
                icon: const Icon(Icons.hub, color: OutrideColors.purple),
                label: Text(
                    _zerotierConnecting
                        ? 'CONNECTING…'
                        : 'CONNECT VIA ZEROTIER',
                    style: OutrideType.rowValue(OutrideColors.onDark)),
                onPressed: _zerotierConnecting
                    ? null
                    : () {
                        setState(() => _zerotierConnecting = true);
                        widget.state
                            .connectZerotierPathManually()
                            .whenComplete(() {
                          if (mounted) {
                            setState(() => _zerotierConnecting = false);
                          }
                        });
                      },
              ),
            ),
          if (_zmetaTransport == 'https' ||
              _zmetaTransport == 'wireguard' ||
              _zmetaTransport == 'zerotier')
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _zmetaTransport == 'https'
                    ? 'LINK: HTTPS — EVENTS POST ENCRYPTED STRAIGHT TO THE HUB.'
                    : _zmetaTransport == 'zerotier'
                        ? 'LINK: ZEROTIER — ACTIVATE THE TUNNEL IN THE ZEROTIER APP.'
                        : 'LINK: WIREGUARD — ACTIVATE THE TUNNEL IN THE WIREGUARD APP.',
                style: OutrideType.section(10)
                    .copyWith(height: 1.6, color: OutrideColors.green),
              ),
            ),
          // ZeroTier join details (spec §3): network ID, the IP with
          // its status, and the node ID used. A RESERVED IP is shown
          // as reserved — never as the mesh's ZeroTier IP. The IP line
          // is omitted when the hub returned no IP, so an empty value
          // never renders as a bare label.
          if (_zmetaTransport == 'zerotier' &&
              _zerotierNetworkId.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'NETWORK ID: $_zerotierNetworkId\n'
                '${_zerotierIp.isEmpty ? '' : '${_zerotierIpConfirmed && _zerotierIpStatus == 'confirmed' ? 'ZEROTIER IP (CONFIRMED): $_zerotierIp' : 'RESERVED ZEROTIER IP (NOT CONFIRMED): $_zerotierIp'}\n'}'
                'NODE ID: $_zerotierNodeId',
                style: OutrideType.section(10)
                    .copyWith(height: 1.6, color: OutrideColors.muted),
              ),
            ),
          // S3: the hub has rejected the ingest token repeatedly — the
          // mesh is almost certainly revoked. Tell the operator to re-join.
          if (_zmetaTransport == 'https' &&
              widget.state.zmetaIngestTokenRejected)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'HUB REJECTED THE TOKEN — RE-JOIN OR CONTACT THE HUB OPERATOR.',
                style: OutrideType.section(10)
                    .copyWith(height: 1.6, color: OutrideColors.red),
              ),
            ),
          // S4: platform ID edited after a join — the hub's token/peer is
          // bound to the old ID, so this mesh must re-join.
          if (_zmetaJoinedPlatformId.isNotEmpty &&
              _zmetaJoinedPlatformId != _zmetaPlatform.text.trim())
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'PLATFORM ID CHANGED — RE-JOIN THE NETWORK.',
                style: OutrideType.section(10)
                    .copyWith(height: 1.6, color: OutrideColors.amber),
              ),
            ),
          const SizedBox(height: 10),
          SwitchListTile(
            title: Text('EMIT ZMETA EVENTS',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              _zmetaTransport == 'https'
                  ? 'SEND EACH DETECTION TO THE HUB OVER HTTPS (EMIT-ONLY).'
                  : _zmetaTransport == 'wireguard'
                      ? 'SEND EACH DETECTION TO A ZMETA GATEWAY OVER WIREGUARD (EMIT-ONLY).'
                      : _zmetaTransport == 'zerotier'
                          ? 'SEND EACH DETECTION TO A ZMETA GATEWAY OVER ZEROTIER (EMIT-ONLY).'
                          : 'SEND EACH DETECTION TO A ZMETA GATEWAY OVER UDP (EMIT-ONLY).',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _zmetaEnabled,
            onChanged: (v) => setState(() => _zmetaEnabled = v),
          ),
          if (_zmetaEnabled) ...[
            const SizedBox(height: 10),
            _field(_zmetaHost, 'Gateway host', 'e.g. 127.0.0.1',
                onChanged: (_) => setState(() {})),
            const SizedBox(height: 10),
            _field(_zmetaPort, 'Gateway UDP port', 'e.g. 5555',
                numeric: true, onChanged: (_) => setState(() {})),
            const SizedBox(height: 10),
            _field(_zmetaPlatform, 'Platform ID (this mesh)',
                'e.g. outride-mesh-1', onChanged: (_) {
              // S4: changing the platform ID after a join voids the join
              // (the hub's token/peer is bound to the OLD id). Clear the
              // transport back to unset until they re-join — including
              // the ZeroTier record, or a stale ZT join would
              // auto-connect later under the wrong platform ID.
              if (_zmetaJoinedPlatformId.isNotEmpty &&
                  _zmetaPlatform.text.trim() != _zmetaJoinedPlatformId &&
                  (_zmetaTransport == 'https' ||
                      _zmetaTransport == 'wireguard' ||
                      _zmetaTransport == 'zerotier')) {
                _zmetaTransport = 'udp';
                _zmetaIngestUrl = '';
                _zmetaIngestFp = '';
                _zerotierNetworkId = '';
                _zerotierNodeId = '';
                _zerotierIp = '';
                _zerotierIpStatus = '';
                _zerotierIpConfirmed = false;
                _zmetaTargetZt = '';
                _save();
              }
              setState(() {});
            }),
            const SizedBox(height: 10),
            SwitchListTile(
              title: Text('LINK SECURED (${_zmetaTransport == 'zerotier' ? 'ZEROTIER' : 'WIREGUARD'})',
                  style: OutrideType.rowValue(OutrideColors.onDark)),
              subtitle: Text(
                _zmetaTransport == 'zerotier'
                    ? 'CONFIRM THE ZEROTIER TUNNEL TO THE GATEWAY IS ACTIVE.'
                    : 'CONFIRM THE WIREGUARD TUNNEL TO THE GATEWAY IS ACTIVE.',
                style: OutrideType.section(10).copyWith(height: 1.6),
              ),
              value: _zmetaSecured,
              onChanged: (v) => setState(() => _zmetaSecured = v),
            ),
            const SizedBox(height: 10),
            SwitchListTile(
              title: Text('MESH HEARTBEAT (PLATFORM_STATUS)',
                  style: OutrideType.rowValue(OutrideColors.onDark)),
              subtitle: Text(
                'PERIODIC "ALIVE" MESSAGE TO THE GATEWAY. DEFAULT OFF.',
                style: OutrideType.section(10).copyWith(height: 1.6),
              ),
              value: _zmetaHeartbeatEnabled,
              onChanged: (v) => setState(() => _zmetaHeartbeatEnabled = v),
            ),
            if (_zmetaHeartbeatEnabled) ...[
              const SizedBox(height: 10),
              _field(_zmetaHeartbeatInterval, 'Heartbeat interval (seconds)',
                  'e.g. 60 (15–600)', numeric: true),
            ],
            if (_zmetaHost.text.trim().isNotEmpty &&
                !_isLocalHost(_zmetaHost.text.trim()) &&
                !_zmetaSecured &&
                _zmetaTransport != 'https')
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  _zmetaTransport == 'zerotier'
                      ? 'WARNING: EXPORTING DETECTIONS TO A NON-LOCAL HOST WITHOUT '
                          'A SECURED LINK. ACTIVATE THE ZEROTIER TUNNEL '
                          '(SEE zmeta_secure/) OR EXPECT INTERCEPTION AND SPOOFING.'
                      : 'WARNING: EXPORTING DETECTIONS TO A NON-LOCAL HOST WITHOUT '
                          'A SECURED LINK. ACTIVATE THE WIREGUARD TUNNEL '
                          '(SEE zmeta_secure/) OR EXPECT INTERCEPTION AND SPOOFING.',
                  style: OutrideType.section(10).copyWith(
                      height: 1.6, color: OutrideColors.red),
                ),
              ),
          ],
        ]),
        // v0.28.0 Fleet: automatic EUD-to-EUD meshing. Status line,
        // "Open Fleet" (dialer + member list), "Forget fleet".
        _section('Fleet', [
          Text(
            widget.state.fleetSummary,
            style: OutrideType.rowValue(widget.state.inFleet
                ? OutrideColors.green
                : OutrideColors.muted),
          ),
          const SizedBox(height: 4),
          Text(
            'EUDS ON THE SAME WI-FI FORM ONE FLEET WITH A 4-DIGIT PIN. NO MANUAL IP ENTRY, NO MANUAL PAIRING.',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            icon: const Icon(Icons.group, color: OutrideColors.purple),
            label: Text('OPEN FLEET…',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            onPressed: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => FleetScreen(state: widget.state),
                ),
              );
              if (mounted) setState(() {});
            },
          ),
          if (widget.state.inFleet) ...[
            const SizedBox(height: 10),
            TextButton(
              onPressed: () async {
                final messenger = ScaffoldMessenger.of(context);
                final confirm = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    backgroundColor: OutrideColors.surface,
                    title: const Text('FORGET FLEET?'),
                    content: const Text(
                      'This EUD leaves the fleet and forgets it. '
                      'The fleet key is deleted. You will need the '
                      '4-digit PIN to join again.',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(false),
                        child: const Text('CANCEL'),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(true),
                        child: const Text('FORGET'),
                      ),
                    ],
                  ),
                );
                if (confirm != true || !mounted) return;
                await widget.state.forgetFleet();
                if (mounted) {
                  setState(() {});
                  messenger.showSnackBar(
                    const SnackBar(
                        content: Text('Fleet forgotten.')),
                  );
                }
              },
              child: const Text('FORGET FLEET'),
            ),
          ],
        ]),
        _section('LiveKit team comms — EXPERIMENTAL', [
          SwitchListTile(
            title: Text('LIVEKIT TRIAL (LAN ONLY)',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'SELF-HOSTED TEAM VOICE/VIDEO ON YOUR LAN. DEFAULT OFF. '
              'NO CLOUD — NON-LAN URLS ARE REFUSED. DETERMINISTIC '
              'ENGINE STAYS IN CHARGE; NO LLM.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _livekitEnabled,
            onChanged: (v) async {
              _livekitTouched = true;
              await LiveKitTrialConfig.setEnabled(v);
              if (mounted) setState(() => _livekitEnabled = v);
            },
          ),
          if (_livekitEnabled) ...[
            TextField(
              controller: _livekitUrl,
              decoration: const InputDecoration(
                  labelText: 'Server URL (ws://LAN-IP:7880)'),
            ),
            TextField(
              controller: _livekitToken,
              obscureText: true,
              decoration: const InputDecoration(
                  labelText: 'Join token (minted on host; blank = keep saved)'),
            ),
            TextField(
              controller: _livekitE2ee,
              obscureText: true,
              decoration: const InputDecoration(
                  labelText: 'E2EE shared key (blank = keep saved)'),
            ),
            const SizedBox(height: 6),
            ElevatedButton(
              onPressed: () async {
                final url = _livekitUrl.text.trim();
                if (!LiveKitTrialConfig.isLanUrl(url)) {
                  setState(() => _livekitNote =
                      'Refused: not a LAN/loopback ws:// URL.');
                  return;
                }
                if (_livekitE2ee.text.trim().isNotEmpty &&
                    !LiveKitTrialConfig.validE2eeKey(
                        _livekitE2ee.text.trim())) {
                  setState(() => _livekitNote =
                      'Refused: E2EE key too weak (16+ chars, no placeholder).');
                  return;
                }
                await LiveKitTrialConfig.setUrl(url);
                await LiveKitTrialConfig.setSecrets(
                    token: _livekitToken.text,
                    e2eeKey: _livekitE2ee.text);
                _livekitToken.clear();
                _livekitE2ee.clear();
                if (mounted) {
                  setState(() => _livekitNote =
                      'Saved. Token/key in secure storage.');
                }
              },
              child: const Text('Save LiveKit trial settings'),
            ),
            TextButton(
              onPressed: () async {
                await LiveKitTrialConfig.clearSecrets();
                if (mounted) {
                  setState(() => _livekitNote = 'Saved token/key cleared.');
                }
              },
              child: const Text('Clear saved token/key'),
            ),
            if (_livekitNote.isNotEmpty)
              Text(_livekitNote,
                  style: OutrideType.section(10).copyWith(height: 1.6)),
            const SizedBox(height: 8),
            const LiveKitTrialTile(),
          ],
        ]),
        _section('Auto-connect', [
          SwitchListTile(
            title: Text('AUTO-CONNECT SILVUS USB',
                style: OutrideType.rowValue(OutrideColors.onDark)),
            subtitle: Text(
              'WHEN A SILVUS RADIO APPEARS ON USB, VALIDATE IT AND ADD IT AUTOMATICALLY.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            value: _autoConnectSilvusUsb,
            onChanged: (v) {
              setState(() => _autoConnectSilvusUsb = v);
              unawaited(
                  widget.state.setAutoConnectSilvusUsb(v));
            },
          ),
        ]),
        const SizedBox(height: 8),
        ElevatedButton(onPressed: _save, child: const Text('Save settings')),
        const SizedBox(height: 16),
        Center(
          child: Text(
            'OUTRIDE — PROTECT THE HERD.\n'
            'Formerly Shepherd — same product, new name.',
            textAlign: TextAlign.center,
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
        ),
        const SizedBox(height: 16),
        _helpTile(),
        const SizedBox(height: 16),
      ],
    );
  }

  /// The single help tile at the bottom of Settings: collapsed by
  /// default, tap to expand/collapse. Holds every explanatory
  /// paragraph that used to sit inline ([_settingsHelp]).
  Widget _helpTile() {
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _helpExpanded = !_helpExpanded),
            child: Row(
              children: [
                Expanded(
                  child: Text('SETTINGS HELP',
                      style: OutrideType.section()),
                ),
                Text(
                  _helpExpanded ? 'TAP TO COLLAPSE' : 'TAP TO EXPAND',
                  style: OutrideType.section(10),
                ),
                const SizedBox(width: 4),
                Icon(
                  _helpExpanded ? Icons.expand_less : Icons.expand_more,
                  color: OutrideColors.purple,
                  size: 20,
                ),
              ],
            ),
          ),
          if (_helpExpanded) ...[
            const SizedBox(height: 12),
            for (final entry in _settingsHelp) ...[
              Text(entry.$1,
                  style: OutrideType.rowValue(OutrideColors.onDark)),
              const SizedBox(height: 2),
              Text(entry.$2,
                  style: OutrideType.section(10).copyWith(height: 1.6)),
              const SizedBox(height: 10),
            ],
          ],
        ],
      ),
    );
  }

  /// Guided "Dial it in" calibration UI, driven by the existing
  /// AppState methods. Double-click-simple: one button to start, one
  /// to re-measure after nudging the named node, Done to finish.
  List<Widget> _calibrationBody() {
    final st = widget.state;
    final cs = st.calibrationState;
    final body = <Widget>[
    ];
    if (cs == CalibrationState.calibrating) {
      body.addAll([
        Text(st.calibrationNote ?? 'CALIBRATING…',
            style: OutrideType.rowValue(OutrideColors.amber)),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: ElevatedButton(
                onPressed: () => st.calibrationNudgeRound(),
                child: const Text('Re-measure'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ElevatedButton(
                onPressed: () async {
                  await st.finishCalibration();
                  if (mounted) setState(() {});
                },
                child: const Text('Done'),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () => st.cancelCalibration(),
              child: const Text('Cancel',
                  style: TextStyle(color: OutrideColors.red)),
            ),
          ],
        ),
      ]);
    } else if (cs == CalibrationState.stable ||
        cs == CalibrationState.degraded) {
      final stable = cs == CalibrationState.stable;
      body.addAll([
        Text(
          stable ? 'FADE LEVELS STABLE' : 'CALIBRATED (DEGRADED MODE)',
          style: OutrideType.rowValue(
              stable ? OutrideColors.green : OutrideColors.amber),
        ),
        if (st.calibrationNote != null) ...[
          const SizedBox(height: 4),
          Text(st.calibrationNote!,
              style: OutrideType.section(10).copyWith(height: 1.6)),
        ],
        if (st.calibrationOwnerSummary.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(st.calibrationOwnerSummary.toUpperCase(),
              style: OutrideType.rowValue(OutrideColors.onDark)
                  .copyWith(fontSize: 12)),
        ],
        const SizedBox(height: 6),
        for (final l in st.calibrationWorstLinks.take(5)) _calibLinkRow(l),
        const SizedBox(height: 10),
        ElevatedButton(
          onPressed: () =>
              st.startCalibration(degradedMode: _calibDegraded),
          child: const Text('Re-calibrate'),
        ),
      ]);
    } else {
      body.addAll([
        SwitchListTile(
          title: Text('DEGRADED MODE',
              style: OutrideType.rowValue(OutrideColors.onDark)),
          subtitle: Text(
            'RUN ON WHATEVER QUIET IS AVAILABLE — FADE LEVELS ARE '
            'PROVISIONAL AND SAY SO.',
            style: OutrideType.section(10).copyWith(height: 1.6),
          ),
          value: _calibDegraded,
          onChanged: (v) => setState(() => _calibDegraded = v),
        ),
        const SizedBox(height: 6),
        ElevatedButton(
          onPressed: () =>
              st.startCalibration(degradedMode: _calibDegraded),
          child: const Text('Calibrate'),
        ),
      ]);
    }
    return body;
  }

  /// One ranked worst-link row, naming the owning nodes by their
  /// display names.
  Widget _calibLinkRow(CalibrationLink l) {
    final st = widget.state;
    String name(String id) =>
        st.nodePositions[id]?.displayName ?? id;
    final parts = l.link.split(' → ');
    final label = parts.length == 2
        ? '${name(parts[0])} → ${name(parts[1])}'
        : l.link;
    final deep = l.fadeDb < -3.0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(label,
                style: OutrideType.rowValue(OutrideColors.onDark)
                    .copyWith(fontSize: 12)),
          ),
          Text(
            '${l.fadeDb >= 0 ? '+' : ''}${l.fadeDb.toStringAsFixed(1)} dB',
            style: OutrideType.rowValue(
                    deep ? OutrideColors.red : OutrideColors.muted)
                .copyWith(fontSize: 12),
          ),
        ],
      ),
    );
  }

  /// SDR station geometry for the passive-Doppler correlator: the SDR
  /// radio's position and the LTE eNB's position (WGS84), converted to
  /// field-local meters at apply time. Without both, the correlator
  /// abstains — silence, never a guess.
  List<Widget> _sdrStationBody() {
    final station = _parseSdrStation();
    final touched = _sdrStationFieldsTouched();
    final status = _sdrAutoStation
        ? (station != null
            ? 'STATUS: AUTO STATION — ${widget.state.sdrGeometryStatus}'
            : touched
                ? 'STATUS: INVALID — THE eNB PAIR IS ALWAYS REQUIRED, '
                    'EVEN UNDER AUTO STATION'
                : 'STATUS: AUTO STATION ON — SET THE eNB TO ARM THE '
                    'CORRELATOR')
        : station != null
            ? 'STATUS: CONFIGURED — DOPPLER CORRELATOR ARMED ON SAVE / START'
            : touched
                ? 'STATUS: INVALID — FILL ALL FOUR COORDINATES OR LEAVE BLANK'
                : 'STATUS: NOT CONFIGURED — THE DOPPLER CORRELATOR ABSTAINS '
                    'UNTIL STATION + eNB ARE SET';
    final statusColor = station != null
        ? OutrideColors.green
        : touched
            ? OutrideColors.red
            : OutrideColors.muted;
    return [
      SwitchListTile(
        title: Text('AUTO STATION (GPS)',
            style: OutrideType.rowValue(OutrideColors.onDark)),
        subtitle: Text(
          'TAKE THE STATION POSITION FROM THIS DEVICE\'S GPS FIX — THE eNB STAYS MANUAL.',
          style: OutrideType.section(10).copyWith(height: 1.6),
        ),
        value: _sdrAutoStation,
        onChanged: (v) => setState(() => _sdrAutoStation = v),
      ),
      const SizedBox(height: 10),
      Row(
        children: [
          Expanded(
              child: _field(_sdrStationLat, 'Station latitude',
                  'e.g. 35.123456',
                  numeric: true, onChanged: (_) => setState(() {}))),
          const SizedBox(width: 8),
          Expanded(
              child: _field(_sdrStationLon, 'Station longitude',
                  'e.g. -78.123456',
                  numeric: true, onChanged: (_) => setState(() {}))),
        ],
      ),
      const SizedBox(height: 10),
      Row(
        children: [
          Expanded(
              child: _field(_sdrEnbLat, 'LTE eNB latitude',
                  'e.g. 35.124000',
                  numeric: true, onChanged: (_) => setState(() {}))),
          const SizedBox(width: 8),
          Expanded(
              child: _field(_sdrEnbLon, 'LTE eNB longitude',
                  'e.g. -78.124000',
                  numeric: true, onChanged: (_) => setState(() {}))),
        ],
      ),
      const SizedBox(height: 10),
      _field(_sdrEnbMhz, 'LTE eNB center (MHz, optional)',
          'e.g. 1865',
          numeric: true, onChanged: (_) => setState(() {})),
      const SizedBox(height: 8),
      Text(status,
          style: OutrideType.section(10)
              .copyWith(height: 1.6, color: statusColor)),
    ];
  }


  Widget _recordRow() {
    final st = widget.state;
    final recording = st.isRecording;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('SESSION RECORDING',
                  style: OutrideType.rowValue(OutrideColors.onDark)),
              Text(
                recording
                    ? 'RECORDING RAW LINK DATA…'
                    : 'CAPTURE RAW SAMPLES TO CSV FOR LATER REPLAY.',
                style: OutrideType.section(10).copyWith(height: 1.6),
              ),
            ],
          ),
        ),
        TextButton(
          onPressed: () async {
            if (recording) {
              final summary = await st.stopRecording();
              _refreshReplayList();
              if (mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(summary)));
                setState(() {});
              }
            } else {
              await st.startRecording();
              if (mounted) {
                final err = st.recorder.lastError;
                if (err != null) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text(err)));
                }
                setState(() {});
              }
            }
          },
          child: Text(recording ? 'STOP' : 'RECORD',
              style: const TextStyle(color: OutrideColors.purple)),
        ),
      ],
    );
  }

  Widget _replayList() {
    final st = widget.state;
    return FutureBuilder(
      future: _replayFuture,
      builder: (context, snap) {
        final files = snap.data ?? [];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('REPLAY A RECORDING',
                    style: OutrideType.rowValue(OutrideColors.onDark)),
                const Spacer(),
                if (st.replaying)
                  TextButton(
                    onPressed: () {
                      st.stopReplay();
                      setState(() {});
                    },
                    child: const Text('STOP REPLAY',
                        style: TextStyle(color: OutrideColors.red)),
                  ),
              ],
            ),
            Text(
              'REPLAYS A RECORDING THROUGH THE LIVE DETECTOR.',
              style: OutrideType.section(10).copyWith(height: 1.6),
            ),
            const SizedBox(height: 6),
            if (files.isEmpty)
              Text('NO RECORDINGS YET',
                  style: OutrideType.rowLabel()),
            for (final f in files.take(10))
              InkWell(
                onTap: st.replaying
                    ? null
                    : () async {
                        await st.startReplay(f.path);
                        if (mounted) setState(() {});
                      },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    children: [
                      const Icon(Icons.play_arrow,
                          color: OutrideColors.purple, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _fileName(f.path),
                          style: OutrideType.rowValue(OutrideColors.onDark)
                              .copyWith(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _section(String title, List<Widget> children) {
    return OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title.toUpperCase(), style: OutrideType.section()),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }

  Widget _field(TextEditingController c, String label, String hint,
      {bool numeric = false, ValueChanged<String>? onChanged}) {
    return TextField(
      controller: c,
      onChanged: onChanged,
      style: OutrideType.rowValue(OutrideColors.onDark),
      decoration:
          InputDecoration(labelText: label.toUpperCase(), hintText: hint),
      keyboardType: numeric
          ? const TextInputType.numberWithOptions(decimal: true)
          : TextInputType.text,
    );
  }
}

/// ArcGIS elevation / geocoding / routing tools (Dec 15 2026).
/// Uses ONLY the saved key from secure storage (AppState) —
/// paste a key above and Save first. No key = buttons explain
/// and no Esri request is made. Geocode results display-only.
class ArcGisToolsPanel extends StatefulWidget {
  const ArcGisToolsPanel({super.key, required this.state});
  final AppState state;

  @override
  State<ArcGisToolsPanel> createState() => _ArcGisToolsPanelState();
}

class _ArcGisToolsPanelState extends State<ArcGisToolsPanel> {
  final TextEditingController _place = TextEditingController();
  String _result = '';
  bool _busy = false;

  @override
  void dispose() {
    _place.dispose();
    super.dispose();
  }

  Future<void> _run(Future<String> Function() query) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _result = 'Asking ArcGIS…';
    });
    String line;
    try {
      line = await query();
    } catch (_) {
      line = 'ArcGIS query failed unexpectedly — nothing changed.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _result = line;
    });
  }

  @override
  Widget build(BuildContext context) {
    // Listen: paste key -> Save must flip OFF to KEY SAVED live.
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) => _panel(context),
    );
  }

  Widget _panel(BuildContext context) {
    final enabled = widget.state.arcGisEnabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          enabled
              ? 'ARCGIS SERVICES: KEY SAVED (SECURE STORAGE)'
              : 'ARCGIS SERVICES: OFF — NO KEY SAVED. PASTE A KEY '
                  'ABOVE AND SAVE TO ENABLE ELEVATION / GEOCODING '
                  '/ ROUTING.',
          style: OutrideType.rowValue(
              enabled ? OutrideColors.green : OutrideColors.amber),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _place,
          style: OutrideType.rowValue(OutrideColors.onDark),
          decoration: const InputDecoration(
            labelText: 'PLACE (FOR GEOCODE / ROUTE)',
            hintText: 'e.g. Fayetteville, NC',
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => _run(widget.state.arcGisElevationHere),
              child: const Text('ELEVATION HERE'),
            ),
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => _run(
                      () => widget.state.arcGisGeocode(_place.text)),
              child: const Text('GEOCODE PLACE'),
            ),
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () =>
                      _run(() => widget.state.arcGisRouteTo(_place.text)),
              child: const Text('ROUTE TO PLACE'),
            ),
          ],
        ),
        if (_result.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(_result,
              style: OutrideType.rowValue(OutrideColors.onDark)),
        ],
        const SizedBox(height: 4),
        Text(
          'CHAT COMMANDS: “ELEVATION HERE”, “WHERE IS <PLACE>”, '
          '“ROUTE TO <PLACE>”. GEOCODE RESULTS ARE DISPLAY-ONLY, '
          'NEVER STORED. POWERED BY ESRI.',
          style: OutrideType.section(10).copyWith(height: 1.6),
        ),
      ],
    );
  }
}
