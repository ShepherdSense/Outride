import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme.dart';

import '../models/link_sample.dart';
import '../models/fetch_event.dart';
import '../models/spectrum_sweep.dart';
import '../models/tracking.dart';
import '../services/discovery.dart';
import '../services/gps_positioning.dart';
import '../services/health.dart';
import '../services/tracker.dart';
import '../services/tripwire.dart';
import '../services/adaptive_baseline.dart';
import '../services/field_activity.dart';
import '../services/radio_driver.dart';
import '../services/meshtastic_driver.dart';
import '../services/esp32_driver.dart';
import '../services/node_udp_hub.dart';
import '../services/camera_driver.dart';
import '../services/confidence_merger.dart';
import '../services/ados_feed.dart';
import '../services/mayara_feed.dart';
import '../services/aryaos_cot.dart';
import '../services/cooperative_feed.dart';
import '../services/cot_listener.dart';
import '../services/cot_publisher.dart';
import '../services/geo_projection.dart';
import '../services/sensor_protocol.dart';
import '../services/track_consistency.dart';
import '../services/generic_sensor_driver.dart';
import '../services/fetch_driver.dart';
import '../services/fetch_voice_alerts.dart';
import '../services/operator_pose.dart';
import '../services/tripwire_notifications.dart';
import '../services/voice_alert_service.dart';
import '../models/sensor_observation.dart';
import '../services/recorder.dart';
import '../services/bench_record.dart';
import '../services/experimental_build.dart';
import '../services/feed_client.dart';
import '../services/feed_server.dart';
import '../services/replay_driver.dart';
import '../services/ai_classifier.dart';
import '../services/drone_type_classifier.dart';
import '../services/noise_filter.dart';
import '../services/track_stitcher.dart';
import '../services/zmeta_adapter.dart';
import '../services/zmeta_https_ingest.dart';
import '../services/zmeta_ingest_store.dart';
import '../services/zmeta_pairing.dart'
    show zmetaIsUsableIngestUrl, zmetaIsValidIpv4, zmetaParseTarget;
import '../services/cloudflare_auto.dart';
import '../services/zerotier_detect.dart';
import '../services/wireguard_detect.dart';
import '../utils/node_ids.dart';
import '../services/wifi_aware.dart';
import '../services/wifi_rtt.dart';
import '../services/wifi_sense.dart';
import '../services/airframe_identity.dart';
import '../services/simulated.dart';
import '../services/simulated_mode.dart';
import '../services/remote_id.dart';
import '../services/remote_id_service.dart';
import '../services/device_signatures.dart';
import '../services/hunt_tracker.dart';
import '../services/arcgis_services.dart';
import '../services/phone_tier.dart';
import '../services/device_autoconnect.dart';
import '../services/fleet_service.dart';
import '../services/fleet_chat.dart';
import '../services/fleet_chat_service.dart';
import '../services/home_discovery.dart';
import '../services/plugin_probe.dart';
import '../services/universal_camera_hub.dart';
import '../services/tailscale_detect.dart';

/// Short display ID: strips the driver namespace (`silvus:90550` → `90550`).
/// (Moved to utils/node_ids.dart; re-exported here for existing callers.)
export '../utils/node_ids.dart';

/// Loopback test shared by the settings UI warning and the fail-closed
/// ZMeta emit gate (canonical definition in services/zmeta_adapter.dart).
export '../services/zmeta_adapter.dart' show zmetaIsLocalHost;

/// Evidence-line wording for one fresh CoT emitter observation.
/// Honesty contract: "coincident" — never "confirmed", never identity.
String cotEmitterEvidenceLine(String callsign) =>
    'RF emitter reported at this position by $callsign (coincident)';

/// Map color per radio driver for the unified map.
Color driverColor(String driverId) {
  switch (driverId) {
    case 'silvus':
      return OutrideColors.blue;
    case 'sim':
      return OutrideColors.green;
    case 'mpu5':
      return OutrideColors.purple;
    case 'harris':
      return OutrideColors.orange;
    case 'sdr':
      return OutrideColors.purple;
    default:
      return OutrideColors.muted;
  }
}

/// Editable connection + detector settings.
class AppSettings {
  AppSettings({
    this.radioIp = '172.17.97.182',
    this.subnet = '172.17.97.0/24',
    this.pollInterval = 0.25,
    this.dipThreshold = 6.0,
    this.confirmPolls = 2,
    this.baselineWindow = 120,
    // v0.29.7: fresh installs open LIVE at full capability (real
    // radios, real sensors). Was true — every fresh download opened
    // in simulated mode and the top bar read SIMULATED. The web sim
    // is forced back to simulated at startup (see resolveSimulatedMode
    // and the AppState web force), so the demo stays a demo.
    this.simulatedMode = false,
    this.autoConnectSilvusUsb = true,
    this.wifiDipThresholdDb = 6.0,
    this.zmetaEnabled = false,
    this.zmetaHost = '127.0.0.1',
    this.zmetaPort = 5555,
    this.zmetaPlatformId = 'outride-mesh-1',
    this.zmetaTransport = 'udp',
    this.zmetaIngestUrl = '',
    this.zmetaIngestFp = '',
    this.zmetaJoinedPlatformId = '',
    this.zmetaCloudflareAuto = true,
    this.zmetaPreCloudflareTransport = '',
    this.zerotierNetworkId = '',
    this.zerotierNodeId = '',
    this.zerotierIp = '',
    this.zerotierIpStatus = '',
    this.zerotierIpConfirmed = false,
    this.zmetaTargetZt = '',
    this.zmetaSecured = false,
    this.zmetaHeartbeatEnabled = false,
    this.zmetaHeartbeatIntervalSec = 60,
    this.cotEmitEnabled = false,
    this.cotEmitUseMulticast = true,
    this.cotMulticastGroup = '239.2.3.1',
    this.cotMulticastPort = 6969,
    this.cotTakHost = '',
    this.cotTakPort = 8087,
    this.cotStaleSeconds = 30,
    this.cotPublishFloor = 0.3,
    this.cotCallsignPrefix = 'OUTRIDE-',
    this.cotAirTypeThreshold = 0.5,
    this.cotListenEnabled = false,
    this.aryaosEnabled = false,
    this.sparrowEnabled = false,
    this.airspaceEnabled = false,
    this.remoteIdSentinelEnabled = false,
    this.adosEnabled = false,
    this.adosHost = '',
    this.mayaraEnabled = false,
    this.mayaraHost = '',
    this.cotListenMulticastGroup = '239.2.3.1',
    this.cotListenMulticastPort = 6969,
    this.cotListenWindowSeconds = 60,
    this.cotEmitterPrefix = 'PREDATOR-',
    this.friendlySerials = '',
    this.remoteIdEnabled = false,
    this.droneEoUrl = 'rtsp://192.168.42.10:5554/subject',
    this.droneIrUrl = 'rtsp://192.168.42.10:6554/infrared',
    this.droneCloudEoUrl = '',
    this.droneCloudIrUrl = '',
    this.droneStreamSource = 'local',
    this.trustedSources = '',
    this.cotCoincidenceRadiusM = 50.0,
    this.sdrStationLat,
    this.sdrStationLon,
    this.sdrEnbLat,
    this.sdrEnbLon,
    this.sdrEnbCenterMhz,
    this.sdrAutoStation = false,
    this.phoneTierEnabled = true,
    this.deviceSignaturesEnabled = false,
    this.arcgisApiKey = '',
  });

  String radioIp;
  String subnet;
  double pollInterval;
  double dipThreshold;
  int confirmPolls;
  int baselineWindow;
  bool simulatedMode;

  /// Auto-connect: when a Silvus radio appears on USB (172.17.97.x
  /// interface), validate it and add it as a radio config automatically.
  /// Never removes configs — unplug only marks the driver offline.
  bool autoConnectSilvusUsb;

  /// WiFi dip depth (dB below rolling median) that counts as a disturbance.
  double wifiDipThresholdDb;

  /// ZMeta export: emit OBSERVATION/INFERENCE events per detection over
  /// UDP to a ZMeta gateway (emit-only). One Outride mesh = one ZMeta
  /// platform_id; the gateway fuses across meshes.
  bool zmetaEnabled;
  String zmetaHost;
  int zmetaPort;
  String zmetaPlatformId;

  /// Transport for ZMeta export: 'udp' (manual host/port, default),
  /// 'https' (hub-issued ingest URL + bearer token — the no-WireGuard
  /// path for forward-deployed operators), 'wireguard' (joined via
  /// invite code; still UDP underneath, to the tunnel address), or
  /// 'zerotier' (joined via invite code with a ZeroTier node ID; still
  /// UDP underneath, to the ZeroTier target 10.99.1.1:5555).
  String zmetaTransport;

  /// HTTPS ingest endpoint for [zmetaTransport] == 'https', set by the
  /// join flow. The bearer token lives in secure storage (see
  /// zmeta_ingest_store.dart), never here.
  String zmetaIngestUrl;

  /// TLS mode for the HTTPS ingest endpoint, captured from the invite
  /// code's certfp at join time: '-' (Cloudflare / public-CA mode) or
  /// 64-hex (pinned self-signed). The emitter builds its HttpClient
  /// accordingly — a pin-mode hub must not silently drop events.
  String zmetaIngestFp;

  /// Platform ID the mesh joined under (set by the join flow). If the
  /// operator later edits [zmetaPlatformId] to something else, the stored
  /// token / hub peer no longer matches — see [zmetaPlatformMismatch].
  String zmetaJoinedPlatformId;

  /// Cloudflare auto-path toggle (in-app Settings switch, default ON):
  /// when a Cloudflare-mode ingest URL is stored and the hub answers,
  /// the transport flips to HTTPS by itself. Turning it off falls back
  /// to [zmetaPreCloudflareTransport] and never flips again until it is
  /// turned back on; a manual connect still works while it is off.
  bool zmetaCloudflareAuto;

  /// Transport the auto-path flipped FROM when it last selected HTTPS
  /// (usually 'udp'). Recorded by the auto-eval only — never by a
  /// manual connect or a join — so turning auto-use off restores the
  /// link the operator had before the auto-path took over. Empty when
  /// the auto-path has never flipped the transport.
  String zmetaPreCloudflareTransport;

  /// ZeroTier join (set by the join flow, cleared by a later
  /// HTTPS/WireGuard join or a platform-ID change). The tunnel itself
  /// comes from the ZeroTier One app — these fields only record what
  /// the hub allocated at redeem time. Nothing ZeroTier is ever
  /// hard-coded: the network ID arrives from the hub, the node ID is
  /// typed by the operator from the ZeroTier app.
  ///
  /// [zerotierIpStatus] is 'reserved' or 'confirmed' ('' when no ZT
  /// join). A RESERVED IP is a hub reservation, NOT confirmed by the
  /// controller — never show it as "Your ZeroTier IP". Only a
  /// 'confirmed' IP (controller read-back verified the member's real
  /// managed IP) is the mesh's ZeroTier IP.
  String zerotierNetworkId;
  String zerotierNodeId;
  String zerotierIp;
  String zerotierIpStatus;
  bool zerotierIpConfirmed;

  /// ZMeta target over ZeroTier (e.g. '10.99.1.1:5555'). Outride's
  /// ZMeta export host/port are set to this target when the ZeroTier
  /// transport is active.
  String zmetaTargetZt;

  /// Operator's acknowledgment that the ZMeta link is secured (WireGuard
  /// tunnel). The app can't verify the tunnel itself — this is the
  /// operator's attestation, and the UI warns when export targets a
  /// non-local host without it.
  bool zmetaSecured;

  /// Opt-in mesh heartbeat: periodic SYSTEM_EVENT / PLATFORM_STATUS
  /// ("alive, here is the platform") for teams on the move. Default off.
  bool zmetaHeartbeatEnabled;

  /// Heartbeat cadence in seconds, clamped 15..600 at apply time.
  int zmetaHeartbeatIntervalSec;

  /// CoT track output (emit-only, defensive-only): publish the fused
  /// track as a CoT event per update — the only bytes Outride ever
  /// sends. Affiliation is always unknown (enforced in CotPublisher).
  bool cotEmitEnabled;

  /// true = UDP multicast (default), false = TAK Server TCP.
  bool cotEmitUseMulticast;
  String cotMulticastGroup;
  int cotMulticastPort;
  String cotTakHost;
  int cotTakPort;

  /// Stale window in seconds (track loss signaled by letting the
  /// event go stale — no explicit deletes).
  int cotStaleSeconds;

  /// Tracks below this displayed confidence are never published.
  double cotPublishFloor;

  /// Emit callsign/uid prefix, e.g. 'OUTRIDE-' (hyphen, no space).
  /// Non-empty, no whitespace (validated at apply time).
  String cotCallsignPrefix;

  /// Type-guess confidence at or above this, with an air-type guess,
  /// emits `a-u-A`; otherwise `a-u-G`. Clamped 0..1.
  double cotAirTypeThreshold;

  /// CoT emitter ingest (RX-only): keep only events whose callsign
  /// starts with [cotEmitterPrefix] and feed spatial coincidences
  /// into the gated merger as upgrade-only corroboration.
  bool cotListenEnabled;

  /// AryaOS cooperative-track ingest (EXPERIMENTAL, 2026-12-11):
  /// ADS-B / AIS / Remote ID / DJI DroneID tracks an AryaOS
  /// gateway republishes as CoT on the listen multicast group.
  /// Receive-only, corroboration-only: cooperative broadcasts
  /// corroborate/upgrade a track, never create or veto one, and
  /// an RF-silent drone emits none of these. Off by default
  /// (a new sensor stays opt-in). Shares the CoT listen socket.
  bool aryaosEnabled;

  /// Sparrow DroneID cooperative CoT ingest (EXPERIMENTAL,
  /// 2026-12-11): Remote ID/DroneID broadcasts a Sparrow receiver
  /// republishes as CoT on the listen group. Receive-only,
  /// corroboration-only, default off. Shares the CoT socket.
  bool sparrowEnabled;

  /// AIRSPACE dongle bridge feed (EXPERIMENTAL): cooperative_track
  /// datagrams from the serial bridge on UDP 49160. Default off.
  bool airspaceEnabled;

  /// remoteid-sentinel sidecar feed + advisory grading
  /// (EXPERIMENTAL). Default off.
  bool remoteIdSentinelEnabled;

  /// Altnautica ADOS read-only HTTP poll (EXPERIMENTAL). Default
  /// off; host operator-entered; API key in secure storage only,
  /// never in settings JSON.
  bool adosEnabled;
  String adosHost;

  /// Mayara marine-radar ARPA ingest (EXPERIMENTAL, 2026-12-12).
  /// GET-only poll of the Signal K Radar API target list;
  /// receive-only (never controls or transmits through the
  /// radar), corroboration-only, default off. In simulated mode
  /// the feed synthesizes labeled SIMULATED tracks and touches
  /// no network. Not hardware-verified.
  bool mayaraEnabled;
  String mayaraHost;

  /// Listen-side multicast destination (operator-tunable, like the
  /// emit side). Defaults match the emit default group/port.
  String cotListenMulticastGroup;
  int cotListenMulticastPort;

  /// Observation lifetime in seconds for the ingest window.
  /// Clamped 10..600 at apply time.
  int cotListenWindowSeconds;

  String cotEmitterPrefix;
  double cotCoincidenceRadiusM;

  /// Friendly airframe registry text (Skydio P1): one airframe per
  /// line, `SERIAL[, CALLSIGN[, A|B]]` — battery-tray ANSI serials,
  /// typed in by the operator. Parsed by FriendlyRegistry. A match
  /// changes rendering/correlation ONLY — it never suppresses a
  /// track or an alert. Empty = no friendly registry.
  String friendlySerials;

  /// Remote ID receiver (Skydio P2): decode ASTM F3411 broadcasts
  /// from BLE advertisements (rides the existing BLE scan) and, on
  /// Android, Wi-Fi beacons in the existing survey. Receive-only.
  /// Off by default (a new sensor stays opt-in).
  bool remoteIdEnabled;

  /// Drone tab stream endpoints (Skydio P3). Vehicle-direct RTSP on
  /// the local link (the Skydio documented fit): EO is the subject
  /// stream, IR the thermal — separate simultaneous streams; the
  /// viewer switches between them, no control channel is used. The
  /// EO stream shows the pilot's selected focal view (wide/tele is
  /// chosen by the pilot, in the single EO stream).
  String droneEoUrl;
  String droneIrUrl;

  /// Cloud-announced stream URLs (Skydio Cloud webhook variant).
  /// Empty = local-link streams only.
  String droneCloudEoUrl;
  String droneCloudIrUrl;

  /// Which endpoint set the Drone tab uses: 'local' or 'cloud'.
  String droneStreamSource;

  /// Comma-separated sender IPs accepted on the unauthenticated UDP
  /// inputs (node beacons/events on 49160 and the CoT multicast
  /// listener). Empty = accept any sender on the segment.
  String trustedSources;

  /// SDR station geometry for the passive-Doppler correlator (WGS84).
  /// Null until the operator configures it in Settings → SDR station;
  /// without all four coordinates the correlator abstains. Converted
  /// to field-local meters (via the GPS field origin when set, else
  /// relative to the station) by [AppState.applySdrStationFromSettings]
  /// and pushed to the SDR drivers with setSdrStation.
  double? sdrStationLat;
  double? sdrStationLon;
  double? sdrEnbLat;
  double? sdrEnbLon;

  /// LTE eNB center frequency (MHz) the geometry refers to. Operator
  /// record, persisted with the coordinates; the bridge's Doppler refs
  /// carry their own tuned center.
  double? sdrEnbCenterMhz;

  /// AUTO station: when true, the SDR station position is taken from
  /// the device's own GPS fix (the SDR host is the device in the field
  /// setup) instead of the hand-entered station coordinates, which are
  /// kept untouched underneath. The eNB position has no honest auto
  /// source (no tower database on-device) and always stays manual.
  bool sdrAutoStation;

  /// Phone-only tier master switch (v0.26.0, Fieldwatch borrow).
  /// Default true, but the tier ONLY activates when no mesh/SDR
  /// hardware is attached (see [AppState.phoneTier]) — mesh users
  /// see zero change from this default.
  bool phoneTierEnabled;

  /// Device-signature library master switch (v0.26.0). Default
  /// false, per the builder suggestion: signature matches are
  /// HYPOTHESES, never identity, and stay opt-in.
  bool deviceSignaturesEnabled;

  /// Selected keyless tile source id (v0.26.0 offline-maps
  /// pattern). Default 'osm_standard' (OpenStreetMap Standard).

  /// Operator-supplied ArcGIS key, in-memory only: loaded from
  /// secure storage, NEVER serialized to settings JSON.
  String arcgisApiKey;

  TripwireConfig get tripwireConfig => TripwireConfig(
        baselineWindow: baselineWindow,
        dipThreshold: dipThreshold,
        confirmPolls: confirmPolls,
      );

  /// ZMeta settings block, persisted to SharedPreferences (the only
  /// settings block currently stored — radio configs, node layout and
  /// the GPS origin have their own keys). Missing keys keep defaults.
  Map<String, dynamic> toJson() => {
        // v0.29.7: the operator's simulated-mode choice persists.
        // Before this it was never stored, so every cold start fell
        // back to the constructor default.
        'simulatedMode': simulatedMode,
        'autoConnectSilvusUsb': autoConnectSilvusUsb,
        // Detector fields (v0.32.0 chat harness): these were settable
        // in Settings but never written here, so a threshold change
        // was lost on restart. Now persisted like the rest.
        'pollInterval': pollInterval,
        'dipThreshold': dipThreshold,
        'confirmPolls': confirmPolls,
        'baselineWindow': baselineWindow,
        'wifiDipThresholdDb': wifiDipThresholdDb,
        'zmetaEnabled': zmetaEnabled,
        'zmetaHost': zmetaHost,
        'zmetaPort': zmetaPort,
        'zmetaPlatformId': zmetaPlatformId,
        'zmetaTransport': zmetaTransport,
        'zmetaIngestUrl': zmetaIngestUrl,
        'zmetaIngestFp': zmetaIngestFp,
        'zmetaJoinedPlatformId': zmetaJoinedPlatformId,
        'zmetaCloudflareAuto': zmetaCloudflareAuto,
        'zmetaPreCloudflareTransport': zmetaPreCloudflareTransport,
        'zerotierNetworkId': zerotierNetworkId,
        'zerotierNodeId': zerotierNodeId,
        'zerotierIp': zerotierIp,
        'zerotierIpStatus': zerotierIpStatus,
        'zerotierIpConfirmed': zerotierIpConfirmed,
        'zmetaTargetZt': zmetaTargetZt,
        'zmetaSecured': zmetaSecured,
        'zmetaHeartbeatEnabled': zmetaHeartbeatEnabled,
        'zmetaHeartbeatIntervalSec': zmetaHeartbeatIntervalSec,
        'cotEmitEnabled': cotEmitEnabled,
        'cotEmitUseMulticast': cotEmitUseMulticast,
        'cotMulticastGroup': cotMulticastGroup,
        'cotMulticastPort': cotMulticastPort,
        'cotTakHost': cotTakHost,
        'cotTakPort': cotTakPort,
        'cotStaleSeconds': cotStaleSeconds,
        'cotPublishFloor': cotPublishFloor,
        'cotCallsignPrefix': cotCallsignPrefix,
        'cotAirTypeThreshold': cotAirTypeThreshold,
        'cotListenEnabled': cotListenEnabled,
        'aryaosEnabled': aryaosEnabled,
        'sparrowEnabled': sparrowEnabled,
        'airspaceEnabled': airspaceEnabled,
        'remoteIdSentinelEnabled': remoteIdSentinelEnabled,
        'adosEnabled': adosEnabled,
        'adosHost': adosHost,
        'mayaraEnabled': mayaraEnabled,
        'mayaraHost': mayaraHost,
        'cotListenMulticastGroup': cotListenMulticastGroup,
        'cotListenMulticastPort': cotListenMulticastPort,
        'cotListenWindowSeconds': cotListenWindowSeconds,
        'cotEmitterPrefix': cotEmitterPrefix,
        'friendlySerials': friendlySerials,
        'remoteIdEnabled': remoteIdEnabled,
        'droneEoUrl': droneEoUrl,
        'droneIrUrl': droneIrUrl,
        'droneCloudEoUrl': droneCloudEoUrl,
        'droneCloudIrUrl': droneCloudIrUrl,
        'droneStreamSource': droneStreamSource,
        'trustedSources': trustedSources,
        'cotCoincidenceRadiusM': cotCoincidenceRadiusM,
        'sdrStationLat': sdrStationLat,
        'sdrStationLon': sdrStationLon,
        'sdrEnbLat': sdrEnbLat,
        'sdrEnbLon': sdrEnbLon,
        'sdrEnbCenterMhz': sdrEnbCenterMhz,
        'sdrAutoStation': sdrAutoStation,
        'phoneTierEnabled': phoneTierEnabled,
        'deviceSignaturesEnabled': deviceSignaturesEnabled,
      };

  void applyJson(Map<String, dynamic> j) {
    // v0.29.7: the stored simulated-mode choice, when present. A
    // missing key keeps the constructor default (LIVE on real apps);
    // the web force in _loadZmetaSettings still overrides it.
    final sm = j['simulatedMode'];
    if (sm is bool) simulatedMode = sm;
    final ac = j['autoConnectSilvusUsb'];
    if (ac is bool) autoConnectSilvusUsb = ac;
    // Detector fields (v0.32.0 chat harness persistence fix — see
    // toJson). Unknown/malformed values keep the defaults.
    final pi = j['pollInterval'];
    if (pi is num) pollInterval = pi.clamp(0.1, 60.0).toDouble();
    final dt = j['dipThreshold'];
    if (dt is num) dipThreshold = dt.clamp(3.0, 12.0).toDouble();
    final cp = j['confirmPolls'];
    if (cp is int) confirmPolls = cp.clamp(1, 5);
    final bw = j['baselineWindow'];
    if (bw is int) baselineWindow = bw.clamp(30, 600);
    final wt = j['wifiDipThresholdDb'];
    if (wt is num) wifiDipThresholdDb = wt.clamp(3.0, 12.0).toDouble();
    final sa = j['sdrAutoStation'];
    if (sa is bool) sdrAutoStation = sa;
    final e = j['zmetaEnabled'];
    if (e is bool) zmetaEnabled = e;
    final h = j['zmetaHost'];
    if (h is String && h.isNotEmpty) zmetaHost = h;
    final p = j['zmetaPort'];
    if (p is int && p > 0 && p < 65536) zmetaPort = p;
    final id = j['zmetaPlatformId'];
    if (id is String && id.isNotEmpty) zmetaPlatformId = id;
    final tr = j['zmetaTransport'];
    if (tr is String &&
        (tr == 'udp' ||
            tr == 'https' ||
            tr == 'wireguard' ||
            tr == 'zerotier')) {
      zmetaTransport = tr;
    }
    final iu = j['zmetaIngestUrl'];
    if (iu is String) zmetaIngestUrl = iu;
    final fp = j['zmetaIngestFp'];
    if (fp is String && (fp == '-' || RegExp(r'^[0-9a-f]{64}$').hasMatch(fp))) {
      zmetaIngestFp = fp;
    }
    final jid = j['zmetaJoinedPlatformId'];
    if (jid is String) zmetaJoinedPlatformId = jid;
    final cfa = j['zmetaCloudflareAuto'];
    if (cfa is bool) zmetaCloudflareAuto = cfa;
    final pcf = j['zmetaPreCloudflareTransport'];
    if (pcf is String &&
        (pcf == 'udp' ||
            pcf == 'https' ||
            pcf == 'wireguard' ||
            pcf == 'zerotier')) {
      zmetaPreCloudflareTransport = pcf;
    }
    // ZeroTier join fields. Validated like everything else here: a
    // malformed stored value drops to its empty default, never into
    // the emitter. The node ID is normalized to lowercase (it is a
    // public identifier, not a credential).
    final ztn = j['zerotierNetworkId'];
    if (ztn is String) {
      final t = ztn.trim().toLowerCase();
      zerotierNetworkId =
          RegExp(r'^[0-9a-f]{16}$').hasMatch(t) ? t : '';
    }
    final ztNode = j['zerotierNodeId'];
    if (ztNode is String) {
      final t = ztNode.trim().toLowerCase();
      zerotierNodeId = RegExp(r'^[0-9a-f]{10}$').hasMatch(t) ? t : '';
    }
    final ztIp = j['zerotierIp'];
    if (ztIp is String) {
      final t = ztIp.trim();
      zerotierIp =
          (zmetaIsValidIpv4(t) && t.startsWith('10.99.1.')) ? t : '';
    }
    final ztStatus = j['zerotierIpStatus'];
    if (ztStatus is String) {
      final t = ztStatus.trim().toLowerCase();
      zerotierIpStatus =
          (t == 'reserved' || t == 'confirmed') ? t : '';
    }
    final ztConf = j['zerotierIpConfirmed'];
    if (ztConf is bool) zerotierIpConfirmed = ztConf;
    final ztTarget = j['zmetaTargetZt'];
    if (ztTarget is String) {
      final t = ztTarget.trim();
      zmetaTargetZt = zmetaParseTarget(t) != null ? t : '';
    }
    // Migration: meshes joined via the WireGuard flow before the
    // transport field existed target the hub's tunnel subnet. The two
    // tunnel pools are DIFFERENT subnets — split them, or a ZeroTier
    // mesh reads as WireGuard (and the Cloudflare guard would then
    // protect the wrong transport):
    //   10.99.1.x (ZeroTier pool) -> 'zerotier'
    //   10.99.0.x (WireGuard pool, and any other 10.99. host) -> 'wireguard'
    // A stored 'wireguard' transport whose host is really a ZeroTier
    // address is the same mislabel — correct it too.
    if (zmetaTransport == 'udp' && zmetaHost.startsWith('10.99.1.')) {
      zmetaTransport = 'zerotier';
    } else if (zmetaTransport == 'udp' && zmetaHost.startsWith('10.99.')) {
      zmetaTransport = 'wireguard';
    } else if (zmetaTransport == 'wireguard' &&
        zmetaHost.startsWith('10.99.1.')) {
      zmetaTransport = 'zerotier';
    }
    final s = j['zmetaSecured'];
    if (s is bool) zmetaSecured = s;
    final hb = j['zmetaHeartbeatEnabled'];
    if (hb is bool) zmetaHeartbeatEnabled = hb;
    final hbi = j['zmetaHeartbeatIntervalSec'];
    if (hbi is int) zmetaHeartbeatIntervalSec = hbi.clamp(15, 600);
    final cotEmit = j['cotEmitEnabled'];
    if (cotEmit is bool) cotEmitEnabled = cotEmit;
    final cotMulti = j['cotEmitUseMulticast'];
    if (cotMulti is bool) cotEmitUseMulticast = cotMulti;
    final cotGroup = j['cotMulticastGroup'];
    if (cotGroup is String && cotGroup.isNotEmpty) {
      cotMulticastGroup = cotGroup;
    }
    final cotMport = j['cotMulticastPort'];
    if (cotMport is int && cotMport > 0 && cotMport < 65536) {
      cotMulticastPort = cotMport;
    }
    final cotHost = j['cotTakHost'];
    if (cotHost is String) cotTakHost = cotHost;
    final cotTport = j['cotTakPort'];
    if (cotTport is int && cotTport > 0 && cotTport < 65536) {
      cotTakPort = cotTport;
    }
    final cotStale = j['cotStaleSeconds'];
    if (cotStale is int) cotStaleSeconds = cotStale.clamp(5, 300);
    final cotFloor = j['cotPublishFloor'];
    if (cotFloor is num) cotPublishFloor = cotFloor.clamp(0.0, 1.0).toDouble();
    final cotCs = j['cotCallsignPrefix'];
    if (cotCs is String &&
        cotCs.isNotEmpty &&
        !RegExp(r'\s').hasMatch(cotCs)) {
      cotCallsignPrefix = cotCs;
    }
    final cotAir = j['cotAirTypeThreshold'];
    if (cotAir is num) {
      cotAirTypeThreshold = cotAir.clamp(0.0, 1.0).toDouble();
    }
    final cotListen = j['cotListenEnabled'];
    if (cotListen is bool) cotListenEnabled = cotListen;
    final aryaosOn = j['aryaosEnabled'];
    if (aryaosOn is bool) aryaosEnabled = aryaosOn;
    final sparrowOn = j['sparrowEnabled'];
    if (sparrowOn is bool) sparrowEnabled = sparrowOn;
    final airspaceOn = j['airspaceEnabled'];
    if (airspaceOn is bool) airspaceEnabled = airspaceOn;
    final sentinelOn = j['remoteIdSentinelEnabled'];
    if (sentinelOn is bool) remoteIdSentinelEnabled = sentinelOn;
    final adosOn = j['adosEnabled'];
    if (adosOn is bool) adosEnabled = adosOn;
    final adosHostV = j['adosHost'];
    if (adosHostV is String) adosHost = adosHostV;
    final mayaraOn = j['mayaraEnabled'];
    if (mayaraOn is bool) mayaraEnabled = mayaraOn;
    final mayaraHostV = j['mayaraHost'];
    if (mayaraHostV is String) {
      mayaraHost = MayaraFeed.sanitizeHost(mayaraHostV);
    }
    final cotListenGroup = j['cotListenMulticastGroup'];
    if (cotListenGroup is String && cotListenGroup.isNotEmpty) {
      cotListenMulticastGroup = cotListenGroup;
    }
    final cotListenPort = j['cotListenMulticastPort'];
    if (cotListenPort is int &&
        cotListenPort > 0 &&
        cotListenPort < 65536) {
      cotListenMulticastPort = cotListenPort;
    }
    final cotListenWindow = j['cotListenWindowSeconds'];
    if (cotListenWindow is int) {
      cotListenWindowSeconds = cotListenWindow.clamp(10, 600);
    }
    final ts = j['trustedSources'];
    if (ts is String) trustedSources = ts;
    final fs = j['friendlySerials'];
    if (fs is String) friendlySerials = fs;
    final ridOn = j['remoteIdEnabled'];
    if (ridOn is bool) remoteIdEnabled = ridOn;
    final dEo = j['droneEoUrl'];
    if (dEo is String && dEo.isNotEmpty) droneEoUrl = dEo;
    final dIr = j['droneIrUrl'];
    if (dIr is String && dIr.isNotEmpty) droneIrUrl = dIr;
    final dCe = j['droneCloudEoUrl'];
    if (dCe is String) droneCloudEoUrl = dCe;
    final dCi = j['droneCloudIrUrl'];
    if (dCi is String) droneCloudIrUrl = dCi;
    final dSrc = j['droneStreamSource'];
    if (dSrc is String && (dSrc == 'local' || dSrc == 'cloud')) {
      droneStreamSource = dSrc;
    }
    final cotPrefix = j['cotEmitterPrefix'];
    if (cotPrefix is String && cotPrefix.isNotEmpty) {
      cotEmitterPrefix = cotPrefix;
    }
    final cotRadius = j['cotCoincidenceRadiusM'];
    if (cotRadius is num) {
      cotCoincidenceRadiusM = cotRadius.clamp(5.0, 500.0).toDouble();
    }
    final pt = j['phoneTierEnabled'];
    if (pt is bool) phoneTierEnabled = pt;
    final ds = j['deviceSignaturesEnabled'];
    if (ds is bool) deviceSignaturesEnabled = ds;
    double? lat(String k) {
      final v = j[k];
      if (v is num) {
        final d = v.toDouble();
        if (d.isFinite) return d;
      }
      return null;
    }

    final slat = lat('sdrStationLat');
    final slon = lat('sdrStationLon');
    final elat = lat('sdrEnbLat');
    final elon = lat('sdrEnbLon');
    // Per-pair all-or-nothing: a partial pair is unconfigured, not a
    // half-applied one. The pairs are independent because AUTO station
    // mode legitimately persists an eNB with no manual station (the
    // station then comes from the phone GPS fix at apply time).
    // Range-checked like the settings UI.
    bool latOk(double? v) => v != null && v >= -90 && v <= 90;
    bool lonOk(double? v) => v != null && v >= -180 && v <= 180;
    if (latOk(slat) && lonOk(slon)) {
      sdrStationLat = slat;
      sdrStationLon = slon;
    }
    if (latOk(elat) && lonOk(elon)) {
      sdrEnbLat = elat;
      sdrEnbLon = elon;
      final mhz = lat('sdrEnbCenterMhz');
      sdrEnbCenterMhz = (mhz != null && mhz > 0) ? mhz : null;
    }
  }
}

/// Central state: polling loop, tripwire processing, tracking fusion,
/// chart history, events, node layout, and persistence.
/// Per-node link-freshness health for the tracking map overlay.
enum NodeHealthStatus {
  /// Every link touching the node is live.
  ok,
  /// Some touching links are stale.
  degraded,
  /// Links exist but all are stale.
  dead,
  /// No links touch this node yet.
  unknown,
}

/// Result of a camera-confirmation request. Upgrade-only by contract:
/// camera evidence may raise displayed confidence, never suppress a
/// detection.
class CameraConfirmationResult {
  const CameraConfirmationResult(this.status, this.note);

  /// 'NOT_CONFIGURED' until a camera integration ships.
  final String status;
  final String note;
}

/// Calibration state machine (adaptive_baseline_spec.md): the
/// deploy-time guided "Dial it in" routine plus the always-on ARTI
/// updater. idle → calibrating → stable; degraded when the routine ran
/// without a proper vacant window, or when ARTI suspect links pile up.
enum CalibrationState {
  /// No calibration performed this session.
  idle,

  /// Guided routine collecting a vacant window.
  calibrating,

  /// Guided routine finished on a proper vacant window.
  stable,

  /// Degraded-mode routine, or suspect links eroding trust.
  degraded,
}

class AppState extends ChangeNotifier {
  /// [cloudflareProbe] overrides the Cloudflare ingest-host probe
  /// (tests only): the real probe opens a real socket, whose error
  /// completion never delivers inside flutter_test's fake-async zone —
  /// a refused connect hangs the widget test instead of failing fast.
  /// Production passes nothing and gets the real probe.
  /// [zerotierProbe] is the same seam for the ZeroTier tunnel check:
  /// production lists the real interfaces, tests inject true/false.
  /// [wireguardProbe] / [wireguardAddressProbe] are the same seams
  /// for the WireGuard tunnel check (detection only — the probe never
  /// flips the transport): production lists the real interfaces,
  /// tests inject true/false and an address.
  /// [isWebOverride] is the same seam for the web sim force (tests
  /// only): production passes nothing and gets the real kIsWeb. The
  /// public web sim always runs simulated — it has no radios — so
  /// AppState forces simulatedMode when this is true, at construction
  /// and again after the async settings load.
  AppState({
    Future<bool?> Function(String url)? cloudflareProbe,
    Future<bool?> Function()? zerotierProbe,
    Future<bool?> Function()? wireguardProbe,
    Future<String?> Function()? wireguardAddressProbe,
    bool? isWebOverride,

    /// Test seam: supply a [HomeDiscovery] with fake hub/watcher
    /// fns instead of the production one (which binds UDP 49160).
    /// Production passes nothing and gets the real coordinator.
    HomeDiscovery? homeDiscoveryOverride,
  })  : _cloudflareProbe = cloudflareProbe ?? probeCloudflareIngest,
        _zerotierProbe = zerotierProbe ?? zerotierTunnelUp,
        _wireguardProbe = wireguardProbe ?? wireguardTunnelUp,
        _wireguardAddressProbe =
            wireguardAddressProbe ?? wireguardLocalAddress,
        _homeDiscoveryOverride = homeDiscoveryOverride,
        _isWeb = isWebOverride ?? kIsWeb {
    // v0.29.7: the PUBLIC web sim always runs simulated. Force it now
    // so the first frame is right even before the async settings load;
    // the load re-applies the same force after reading stored settings.
    // The EXPERIMENTAL web build is exempt: it is a live-feed client
    // (default LIVE, simulated only as an explicit toggle).
    if (_isWeb && !kIsExperimentalBuild) settings.simulatedMode = true;
    _tripwire.attachAdaptiveBaseline(_adaptive);
    _loadLayout();
    _loadGpsOrigin();
    _loadZmetaSettings();
    _loadFetchVoiceSettings();
    _initCameraDriver();
    _wireSkydio();
    _radiosReady = _loadRadios();
    // Home discovery: passive announce listening + USB watchers +
    // remembered devices, from boot — the home page lists gear
    // before Start is ever hit. The web sim has no UDP socket, so
    // it keeps the remembered rows only (see _initHomeDiscovery).
    _initHomeDiscovery();
    // v0.26.0: user signatures load in the background; missing
    // file = built-in catalog only, never a boot failure.
    unawaited(loadUserSignatures());
    // v0.28.0 Fleet: load the remembered fleet record; if one
    // exists, start listening + beaconing so it auto-rejoins on
    // sight. Unjoined EUDs start listening when the Fleet screen
    // opens (ensureFleetListening), not at boot.
    unawaited(_initFleet());
    // Fire-and-forget: events simply carry no AI label until it lands.
    DisturbanceClassifier.load().then((c) => _classifier = c);
    DroneTypeClassifier.load().then((c) => _droneTypeClassifier = c);
    NoiseFilter.load().then((f) => _noiseFilter = f);
    TrackStitcher.load().then((s) => _stitcher = s);
  }

  /// Cloudflare ingest-host probe (see the constructor doc): the real
  /// [probeCloudflareIngest] in production, an injected fake in tests.
  final Future<bool?> Function(String url) _cloudflareProbe;

  /// ZeroTier tunnel probe (see the constructor doc): the real
  /// [zerotierTunnelUp] in production, an injected fake in tests.
  final Future<bool?> Function() _zerotierProbe;

  /// WireGuard tunnel probe (see the constructor doc): the real
  /// [wireguardTunnelUp] in production, an injected fake in tests.
  final Future<bool?> Function() _wireguardProbe;

  /// WireGuard tunnel-address probe (see the constructor doc): the
  /// real [wireguardLocalAddress] in production, an injected fake in
  /// tests.
  final Future<String?> Function() _wireguardAddressProbe;

  /// Whether this is the web build (see the constructor doc): the real
  /// [kIsWeb] in production, an injected value in tests.
  final bool _isWeb;

  /// Public read of [_isWeb] for screens that must behave differently
  /// on web (e.g. the Settings simulated-mode switch, which is
  /// disabled on the web sim). The screen cannot use kIsWeb here:
  /// kIsWeb is false under flutter_test, so the disabled state would
  /// be untestable.
  bool get isWeb => _isWeb;

  /// Completes when the saved radio list has been read. START waits for
  /// it: otherwise a quick START on a cold launch saw an empty list,
  /// "migrated" the legacy single radio, and overwrote the saved radios.
  late final Future<void> _radiosReady;
  bool _radiosLoaded = false;
  bool _startPending = false;
  bool _disposed = false;

  /// Last timestamp processed per link. A driver may re-report its latest
  /// reading on every poll (the sweeping SDR does); feeding that replay
  /// to the tripwire would let ONE reading satisfy "N confirming polls"
  /// and would stuff the baseline with duplicates.
  final Map<String, DateTime> _lastSampleTs = {};

  DateTime? _lastNotify;
  bool _notifyTrailScheduled = false;

  /// Frame-coalesced notify: first call in a burst is synchronous
  /// (tests + alert paths unchanged); bursts inside 16 ms collapse to
  /// one trailing notify on the next frame so a poll storm can't
  /// rebuild every screen listener dozens of times per frame on the
  /// UI isolate. A post-frame callback, not a Timer: a 16 ms timer
  /// outlived widget-tree disposal in tests (and could fire after
  /// shutdown began in the app) whenever AppState itself was not
  /// disposed first — the frame callback is bound to the frame the
  /// rebuild would land in anyway, and dispose() drops it.
  @override
  void notifyListeners() {
    if (_disposed) return;
    final now = DateTime.now();
    final last = _lastNotify;
    if (last != null && now.difference(last).inMilliseconds < 16) {
      if (!_notifyTrailScheduled) {
        _notifyTrailScheduled = true;
        void trail() {
          _notifyTrailScheduled = false;
          if (_disposed) return;
          _lastNotify = DateTime.now();
          super.notifyListeners();
        }

        try {
          WidgetsBinding.instance.addPostFrameCallback((_) => trail());
          WidgetsBinding.instance.scheduleFrame();
        } catch (_) {
          // No binding (plain unit test / headless surface): a
          // microtask still collapses the synchronous burst.
          scheduleMicrotask(trail);
        }
      }
      return;
    }
    _lastNotify = now;
    super.notifyListeners();
  }

  /// Embedded disturbance classifier (tiny trained net). Null until the
  /// bundled model asset loads — or if the asset is missing.
  DisturbanceClassifier? _classifier;

  /// Embedded drone-type classifier (tiny trained net). Null until the
  /// bundled model asset loads — or if the asset is missing.
  DroneTypeClassifier? _droneTypeClassifier;

  /// Embedded false-alarm / noise filter (tiny trained net). Null until
  /// the bundled model asset loads — or if the asset is missing.
  NoiseFilter? _noiseFilter;

  /// ZMeta emit-only exporter. Created lazily on first use so a disabled
  /// export path holds no socket.
  ZMetaEmitter? _zmeta;

  /// Serializes ZMeta sends: one flight at a time, so concurrent poll
  /// ticks can't interleave datagrams or churn sockets. Batches that
  /// arrive while a send is in flight queue here instead of being
  /// dropped.
  final List<CrossingEvent> _zmetaQueue = [];
  bool _emitting = false;

  ZMetaEmitter _zmetaEmitter() {
    final cur = _zmeta;
    if (cur != null && cur.host == settings.zmetaHost && cur.port == settings.zmetaPort) {
      return cur;
    }
    cur?.close();
    final next = ZMetaEmitter(host: settings.zmetaHost, port: settings.zmetaPort);
    _zmeta = next;
    return next;
  }

  /// HTTPS ingest emitter (no-WireGuard path). Created lazily like the
  /// UDP one. The token comes from secure storage via the provider;
  /// the emitter caches it briefly (30 s) and drops the cache on any
  /// 401/403 and on every settings save, so a revoked-then-rejoined
  /// token takes effect without an app restart.
  ZMetaHttpsEmitter? _zmetaHttps;

  ZMetaHttpsEmitter _zmetaHttpsEmitter() {
    final cur = _zmetaHttps;
    if (cur != null &&
        cur.ingestUrl == settings.zmetaIngestUrl &&
        cur.fpMode == settings.zmetaIngestFp) {
      return cur;
    }
    cur?.close();
    final next = ZMetaHttpsEmitter(
      ingestUrl: settings.zmetaIngestUrl,
      fpMode: settings.zmetaIngestFp,
      tokenProvider: () {
        final platform = settings.zmetaPlatformId.trim().isEmpty
            ? 'outride-mesh-1'
            : settings.zmetaPlatformId.trim();
        return ZmetaIngestStore.readToken(platform);
      },
    );
    _zmetaHttps = next;
    return next;
  }

  /// S3: true once the hub has rejected the ingest token 5 times running.
  /// The settings screen turns this into a re-join prompt.
  bool get zmetaIngestTokenRejected => _zmetaHttps?.tokenRejected ?? false;

  /// S4: the operator changed the platform ID after joining (the stored
  /// token / hub peer is bound to the OLD id). Emission must stop until
  /// they re-join under the new id.
  bool get zmetaPlatformMismatch {
    final t = settings.zmetaTransport;
    if (t != 'https' && t != 'wireguard' && t != 'zerotier') return false;
    final joined = settings.zmetaJoinedPlatformId.trim();
    if (joined.isEmpty) return false;
    return joined != settings.zmetaPlatformId.trim();
  }

  /// Fail-closed emit gate, transport-aware. UDP keeps the existing
  /// rule (loopback always OK; a remote host needs the operator's
  /// secured-link attestation). HTTPS is gated on a usable ingest URL —
  /// TLS plus the bearer token IS the secured link there. A platform ID
  /// changed after joining (S4) stops all joined transports cold.
  bool _zmetaEmitAllowed() {
    if (zmetaPlatformMismatch) return false;
    if (settings.zmetaTransport == 'https') {
      return zmetaIsUsableIngestUrl(settings.zmetaIngestUrl);
    }
    return zmetaIsLocalHost(settings.zmetaHost) || settings.zmetaSecured;
  }

  /// Send closure for the active transport. Both emitters share the
  /// `send(Map)` shape and swallow their own failures, so call sites
  /// don't care which transport is active.
  ZmetaSend _zmetaSendFn() {
    if (settings.zmetaTransport == 'https' &&
        settings.zmetaIngestUrl.isNotEmpty) {
      return _zmetaHttpsEmitter().send;
    }
    return _zmetaEmitter().send;
  }

  /// Cloudflare auto-path status: true when the stored Cloudflare-mode
  /// ingest URL is selected AND its host answered the probe — i.e. the
  /// Cloudflare path is actually live, not just configured. Runtime-only;
  /// not persisted.
  bool cloudflarePathActive = false;

  /// Short reason for [cloudflarePathActive]: 'active', 'offline',
  /// 'not configured', 'wireguard', 'zerotier' (ZeroTier joined — the
  /// Cloudflare path never overrides it), 'auto-off' (hub up, auto-use
  /// off — connect by hand), or 'unavailable' (web: no probe).
  /// Runtime-only.
  String cloudflarePathReason = 'not configured';

  /// Cloudflare auto-path evaluation: probe the stored ingest host and
  /// select the transport per [selectZmetaTransport].
  ///
  /// Runs once at boot (from _loadZmetaSettings, after the persisted
  /// settings land) and every [kCloudflareRecheckInterval] while ZMeta
  /// export is on. Never throws and never blocks startup — callers
  /// always use unawaited. Fail-open: a failed probe leaves the
  /// transport exactly as it is (offline keeps working on UDP/local)
  /// and the next re-check tries again; nothing here sits retrying.
  /// [manual] is the one-shot manual connect: it evaluates as if
  /// auto-use were on for this single run, so the operator can switch
  /// to the Cloudflare path by hand while the toggle is off.
  Future<void> evaluateCloudflarePath({bool manual = false}) async {
    if (_disposed) return;
    final url = settings.zmetaIngestUrl;
    final fp = settings.zmetaIngestFp;
    final current = settings.zmetaTransport;
    final joined = settings.zmetaJoinedPlatformId;
    // Probe only when there is a Cloudflare-mode URL and no joined
    // tunnel is protecting the transport — a WireGuard OR ZeroTier
    // join is never overridden, so there is nothing to reach. The
    // probe touches no destination beyond the already-stored ingest host.
    bool? reachable;
    final tunnelJoined = (current == 'wireguard' || current == 'zerotier') &&
        joined.trim().isNotEmpty;
    if (isCloudflareIngestUrl(url, fp) && !tunnelJoined) {
      reachable = await _cloudflareProbe(url);
      if (_disposed) return;
    }
    // The probe is async (up to 3 s): a WireGuard/ZeroTier join, a
    // re-join, or a new ingest URL may have landed while it was in
    // flight. Decide from the LIVE settings, never from the pre-probe
    // snapshot — a mid-probe tunnel join must never be flipped away
    // (rule a). If the ingest URL changed under us, this run bails:
    // the probe result belongs to the old host, and the new settings
    // trigger their own evaluation, which probes the new host.
    final liveUrl = settings.zmetaIngestUrl;
    final liveFp = settings.zmetaIngestFp;
    if (reachable != null && (liveUrl != url || liveFp != fp)) return;
    final liveCurrent = settings.zmetaTransport;
    final liveJoined = settings.zmetaJoinedPlatformId;
    final decision = selectZmetaTransport(
      currentTransport: liveCurrent,
      joinedPlatformId: liveJoined,
      ingestUrl: liveUrl,
      ingestFp: liveFp,
      internetReachable: reachable,
      autoEnabled: manual ? true : settings.zmetaCloudflareAuto,
    );
    if (_disposed) return;
    final flipped = decision.transport != settings.zmetaTransport;
    if (flipped) {
      // Record the transport the auto-path flipped FROM, so turning
      // auto-use off can fall back to it. A manual flip records
      // nothing — it is the operator's own choice, not the auto-path's.
      if (!manual && decision.transport == 'https') {
        settings.zmetaPreCloudflareTransport = settings.zmetaTransport;
      }
      settings.zmetaTransport = decision.transport;
      unawaited(_saveSettings());
    }
    final wasActive = cloudflarePathActive;
    final wasReason = cloudflarePathReason;
    cloudflarePathActive =
        decision.transport == 'https' && reachable == true;
    cloudflarePathReason = decision.reason;
    // Notify only on a real change: the re-check timer fires every
    // few minutes, and a no-op evaluation must not rebuild listeners.
    if (flipped ||
        cloudflarePathActive != wasActive ||
        cloudflarePathReason != wasReason) {
      notifyListeners();
    }
  }

  /// Manual connect: probe the stored Cloudflare hub now and switch to
  /// it when it answers, even if auto-use is off. Returns true when
  /// the switch happened (the path is active). Never throws; never
  /// touches a WireGuard join.
  Future<bool> connectCloudflarePathManually() async {
    if (_disposed) return false;
    await evaluateCloudflarePath(manual: true);
    return cloudflarePathActive;
  }

  /// In-app Cloudflare auto-path toggle (Settings switch): takes
  /// effect immediately, persists like any other setting. Turning it
  /// off falls back to the transport the auto-path flipped from (if
  /// it flipped one); turning it on re-evaluates right away.
  Future<void> setCloudflareAuto(bool value) async {
    if (_disposed) return;
    final was = settings.zmetaCloudflareAuto;
    settings.zmetaCloudflareAuto = value;
    if (!value && was) {
      final prev = settings.zmetaPreCloudflareTransport;
      if (settings.zmetaTransport == 'https' && prev.isNotEmpty) {
        settings.zmetaTransport = prev;
        settings.zmetaPreCloudflareTransport = '';
      }
    }
    unawaited(_saveSettings());
    notifyListeners();
    unawaited(evaluateCloudflarePath());
  }

  /// ZeroTier path status: true when the ZeroTier transport is selected
  /// AND the tunnel is actually up — i.e. the ZeroTier path is live,
  /// not just configured. Runtime-only; not persisted.
  bool zerotierPathActive = false;

  /// Last probe result: true when a local address in 10.99.1.0/24 was
  /// seen (the ZeroTier One app has the tunnel up), false when none
  /// was, false on web where there is no tunnel to see. Runtime-only.
  /// The Settings screen uses this for the manual "CONNECT VIA
  /// ZEROTIER" button: the tunnel can be up while the transport is
  /// still on something else.
  bool zerotierTunnelDetected = false;

  /// Short reason for [zerotierPathActive]: 'active' (ZeroTier
  /// selected and the tunnel is up), 'down' (a ZeroTier join is stored
  /// but the tunnel is not up), 'wireguard' (a WireGuard join outranks
  /// ZeroTier — the tunnel may be up, but WireGuard owns the link),
  /// 'not configured' (no ZeroTier join stored, or no usable ZeroTier
  /// target), or 'unavailable' (web: no probe). Runtime-only.
  String zerotierPathReason = 'not configured';

  /// ZeroTier auto-connect evaluation: recognize the tunnel and connect
  /// over it — detection drives connection, not just a status line.
  ///
  /// Runs once at boot (from _loadZmetaSettings, after the persisted
  /// settings land) and every [kZerotierRecheckInterval] while ZMeta
  /// export is on and a ZeroTier join is stored. Never throws and
  /// never blocks startup — callers always use unawaited. Fail-open:
  /// a tunnel that is down leaves the transport exactly as it is
  /// (offline keeps working on UDP/HTTPS) and the next re-check tries
  /// again; nothing here sits retrying.
  ///
  /// Rules, mirroring the Cloudflare auto-path:
  ///   a. A WireGuard join is NEVER overridden — WireGuard stays.
  ///   b. When a ZeroTier join is stored and the tunnel is up, the
  ///      transport selects 'zerotier' and host/port are set to the
  ///      stored ZeroTier target (10.99.1.1:5555). The operator can
  ///      also connect by hand (connectZerotierPathManually) — the
  ///      same evaluation, on demand.
  ///   c. When the tunnel is down, the transport is left exactly as
  ///      it is — the auto-path only ever flips TO 'zerotier', never
  ///      away. A tunnel that drops mid-operation does not silently
  ///      re-route events; the operator switches by hand.
  Future<void> evaluateZerotierPath() async {
    if (_disposed) return;
    final hasJoin = settings.zerotierNetworkId.trim().isNotEmpty ||
        settings.zmetaTargetZt.trim().isNotEmpty;
    if (!hasJoin) {
      _setZerotierStatus(detected: false, reason: 'not configured');
      return;
    }
    final detected = await _zerotierProbe();
    if (_disposed) return;
    // The probe is async: a re-join (or a platform-ID change clearing
    // the join) may have landed while it was in flight. Decide from
    // the LIVE settings — a join that vanished under us ends the run.
    final liveHasJoin = settings.zerotierNetworkId.trim().isNotEmpty ||
        settings.zmetaTargetZt.trim().isNotEmpty;
    if (!liveHasJoin) {
      _setZerotierStatus(detected: false, reason: 'not configured');
      return;
    }
    final liveCurrent = settings.zmetaTransport;
    final liveJoined = settings.zmetaJoinedPlatformId;
    if (detected == null) {
      _setZerotierStatus(detected: false, reason: 'unavailable');
      return;
    }
    if (!detected) {
      // Tunnel down: report it, leave the transport alone (rule c).
      _setZerotierStatus(detected: false, reason: 'down');
      return;
    }
    // Tunnel up. WireGuard is never overridden (rule a) — a stored
    // WireGuard join outranks ZeroTier.
    if (liveCurrent == 'wireguard' && liveJoined.trim().isNotEmpty) {
      _setZerotierStatus(detected: true, reason: 'wireguard');
      return;
    }
    if (liveCurrent == 'zerotier') {
      _setZerotierStatus(detected: true, reason: 'active');
      return;
    }
    // Flip TO 'zerotier' (rule b): host/port come from the stored
    // ZeroTier target. No usable target means no flip — report it as
    // not configured rather than claiming a live link.
    final target = zmetaParseTarget(settings.zmetaTargetZt);
    if (target == null) {
      _setZerotierStatus(detected: true, reason: 'not configured');
      return;
    }
    settings.zmetaTransport = 'zerotier';
    settings.zmetaHost = target.host;
    settings.zmetaPort = target.port;
    unawaited(_saveSettings());
    // The Cloudflare status is derived from the transport by the
    // Cloudflare eval, which only runs every 5 minutes — until then
    // it would still claim 'active' while the link is ZeroTier.
    // Clear it here so Settings never shows two live paths at once.
    // (The notify inside _setZerotierStatus below covers this change:
    // zerotierPathActive flips false→true in the same call.)
    cloudflarePathActive = false;
    cloudflarePathReason = 'zerotier';
    _setZerotierStatus(detected: true, reason: 'active');
  }

  /// Shared status write for [evaluateZerotierPath]: updates the
  /// runtime-only ZeroTier fields and notifies only on a real change.
  void _setZerotierStatus({required bool detected, required String reason}) {
    final wasDetected = zerotierTunnelDetected;
    final wasActive = zerotierPathActive;
    final wasReason = zerotierPathReason;
    zerotierTunnelDetected = detected;
    zerotierPathActive =
        settings.zmetaTransport == 'zerotier' && detected && reason == 'active';
    zerotierPathReason = reason;
    if (zerotierTunnelDetected != wasDetected ||
        zerotierPathActive != wasActive ||
        zerotierPathReason != wasReason) {
      notifyListeners();
    }
  }

  /// Manual connect: check the ZeroTier tunnel now and switch to it
  /// when it is up, even if the re-check timer has not fired yet.
  /// Returns true when the ZeroTier path is active afterwards. Never
  /// throws; never touches a WireGuard join.
  Future<bool> connectZerotierPathManually() async {
    if (_disposed) return false;
    await evaluateZerotierPath();
    return zerotierPathActive;
  }

  /// WireGuard tunnel status (v0.30.1, Tunnels & Feeds): null until
  /// the first probe runs (and on web, where there is no tunnel to
  /// see — null means "not probed", never "down"), true when a local
  /// address in 10.99.0.0/24 was seen, false when none was.
  /// Runtime-only; not persisted.
  bool? wireguardTunnelDetected;

  /// The device's own WireGuard tunnel address when the tunnel is up,
  /// else null. Runtime-only; not persisted.
  String? wireguardDetectedAddress;

  /// WireGuard tunnel re-evaluation: recognize the tunnel and report
  /// it — detection ONLY, never a transport flip. A stored WireGuard
  /// join already owns the transport; this evaluation only answers
  /// "is the WireGuard app's tunnel up right now" for the Tunnels &
  /// Feeds screens. Runs once at boot (from _loadZmetaSettings) and
  /// on demand from the WireGuard detail screen's Re-check button.
  /// Never throws and never blocks startup — callers always use
  /// unawaited. Fail-open: a failed probe leaves the previous status
  /// alone and the next re-check tries again.
  Future<void> evaluateWireguardPath() async {
    if (_disposed) return;
    final detected = await _wireguardProbe();
    if (_disposed) return;
    final address =
        detected == true ? await _wireguardAddressProbe() : null;
    if (_disposed) return;
    final wasDetected = wireguardTunnelDetected;
    final wasAddress = wireguardDetectedAddress;
    wireguardTunnelDetected = detected;
    wireguardDetectedAddress = address;
    if (wireguardTunnelDetected != wasDetected ||
        wireguardDetectedAddress != wasAddress) {
      notifyListeners();
    }
  }

  /// Last known phone position (best-effort cache). Refreshed whenever
  /// the operator captures a node position and periodically while ZMeta
  /// export is on, so per-observation geo and the heartbeat move with a
  /// dismounted team. Null until the first successful fix.
  ({double lat, double lon, double altM, double accuracyM, DateTime at})?
      _lastPhoneFix;

  /// Best-effort phone fix refresh. Never throws; a failure just leaves
  /// the previous fix (or null) in place.
  Future<void> refreshPhoneFix() async {
    try {
      final fix = await GpsPositioning.currentFix();
      _lastPhoneFix = (
        lat: fix.lat,
        lon: fix.lon,
        altM: fix.altitudeM,
        accuracyM: fix.accuracyM,
        at: DateTime.now(),
      );
      // AUTO station rides the phone fix: a fresh fix (re)arms the
      // Doppler geometry, and the 25 m gate inside decides whether
      // the device has moved enough to matter. allowKick:false —
      // this IS the refresh, it must not kick another one.
      if (settings.sdrAutoStation) _applySdrStation(allowKick: false);
    } catch (_) {}
  }

  /// Platform-level position: fresh phone fix, else the centroid of all
  /// GPS-positioned nodes, else null. Used by the heartbeat and as the
  /// fallback inside [bestKnownGeoFor].
  ZmetaSensorGeo? _platformGeo() {
    final fix = _lastPhoneFix;
    if (fix != null &&
        DateTime.now().difference(fix.at).inMinutes < 10 &&
        fix.lat.isFinite &&
        fix.lon.isFinite) {
      return ZmetaSensorGeo(
        lat: fix.lat,
        lon: fix.lon,
        altM: fix.altM.isFinite ? fix.altM : null,
        source: 'phone-gps',
        accuracyM: fix.accuracyM.isFinite ? fix.accuracyM : null,
        ageSec: DateTime.now().difference(fix.at).inSeconds,
      );
    }
    double latSum = 0, lonSum = 0;
    var n = 0;
    for (final node in effectiveNodes.values) {
      if (node.lat != null && node.lon != null) {
        latSum += node.lat!;
        lonSum += node.lon!;
        n++;
      }
    }
    if (n > 0) {
      return ZmetaSensorGeo(
        lat: latSum / n,
        lon: lonSum / n,
        source: 'node-centroid',
      );
    }
    return null;
  }

  /// Best-known SENSOR (detector) position for one link's observation,
  /// or null when nothing honest is available.
  ///
  /// Preference order:
  /// 1. Midpoint of the two link endpoints, when both are mesh nodes
  ///    with operator-surveyed GPS positions (static; trusted until
  ///    re-captured).
  /// 2. Platform position ([_platformGeo]): fresh phone fix, else node
  ///    centroid.
  ///
  /// This is the DETECTOR's position, never the target's. Canonical
  /// geo is declared 2-D (ZMeta 21.8); the device-reported altitude
  /// rides in features, flagged as not-verified-HAE.
  ZmetaSensorGeo? bestKnownGeoFor(String linkKey) {
    final parts = linkKey.split(' → ');
    if (parts.length == 2) {
      final a = effectiveNodes[parts[0]];
      final b = effectiveNodes[parts[1]];
      if (a?.lat != null && a?.lon != null && b?.lat != null && b?.lon != null) {
        return ZmetaSensorGeo(
          lat: (a!.lat! + b!.lat!) / 2,
          lon: (a.lon! + b.lon!) / 2,
          source: 'node-midpoint',
        );
      }
    }
    return _platformGeo();
  }

  /// ZMeta background timers: phone-fix refresh while export is on, and
  /// the opt-in heartbeat. Called from applySettings; stop() cancels.
  Timer? _zmetaFixTimer;
  Timer? _zmetaHeartbeatTimer;
  Timer? _cloudflareRecheckTimer;
  Timer? _zerotierRecheckTimer;

  void _configureZmetaTimers() {
    _zmetaFixTimer?.cancel();
    _zmetaHeartbeatTimer?.cancel();
    _zmetaFixTimer = null;
    _zmetaHeartbeatTimer = null;
    _cloudflareRecheckTimer?.cancel();
    _cloudflareRecheckTimer = null;
    _zerotierRecheckTimer?.cancel();
    _zerotierRecheckTimer = null;
    if (!settings.zmetaEnabled) return;
    // Keep the phone fix warm so per-observation geo moves with the
    // team. Best-effort; failures are silent by design.
    unawaited(refreshPhoneFix());
    _zmetaFixTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => unawaited(refreshPhoneFix()),
    );
    if (settings.zmetaHeartbeatEnabled) {
      final interval =
          settings.zmetaHeartbeatIntervalSec.clamp(15, 600);
      _zmetaHeartbeatTimer = Timer.periodic(
        Duration(seconds: interval),
        (_) => unawaited(_emitZmetaHeartbeat()),
      );
    }
    // Cloudflare auto-path: re-check the stored hub every few minutes
    // so a hub that comes up later connects by itself (and a hub that
    // goes down is reported). A failed probe changes nothing — the
    // transport stays as it is until the next re-check.
    _startCloudflareRecheckTimer();
    // ZeroTier auto-connect: same idea, on the local tunnel — re-check
    // every minute so a tunnel that comes up later connects by itself.
    _startZerotierRecheckTimer();
    // A settings save is also a re-evaluation point (a fresh join may
    // have stored a Cloudflare-mode URL) — run once now, unawaited.
    unawaited(evaluateCloudflarePath());
    unawaited(evaluateZerotierPath());
  }

  /// (Re)start the Cloudflare re-check timer. Runs only while ZMeta
  /// export is on AND a Cloudflare-mode ingest URL is stored — there
  /// is nothing to re-check otherwise. Called from _configureZmetaTimers
  /// (settings save) and from _loadZmetaSettings (boot): unlike the
  /// fix/heartbeat timers, which only start after a save, the re-check
  /// must run from boot so a hub that comes up later connects without
  /// anyone opening Settings first.
  void _startCloudflareRecheckTimer() {
    _cloudflareRecheckTimer?.cancel();
    _cloudflareRecheckTimer = null;
    if (_disposed) return;
    if (!settings.zmetaEnabled) return;
    if (!isCloudflareIngestUrl(
        settings.zmetaIngestUrl, settings.zmetaIngestFp)) {
      return;
    }
    _cloudflareRecheckTimer = Timer.periodic(
      kCloudflareRecheckInterval,
      (_) => unawaited(evaluateCloudflarePath()),
    );
  }

  /// (Re)start the ZeroTier re-check timer. Runs only while ZMeta
  /// export is on AND a ZeroTier join is stored — there is nothing to
  /// re-check otherwise. Called from _configureZmetaTimers (settings
  /// save) and from _loadZmetaSettings (boot): like the Cloudflare
  /// timer, it must run from boot so a tunnel that comes up later
  /// connects without anyone opening Settings first. The check is
  /// local-only (one interface list), so a one-minute interval is
  /// cheap — an operator who just joined the network in the ZeroTier
  /// app should not wait five minutes for Outride to notice.
  void _startZerotierRecheckTimer() {
    _zerotierRecheckTimer?.cancel();
    _zerotierRecheckTimer = null;
    if (_disposed) return;
    if (!settings.zmetaEnabled) return;
    if (settings.zerotierNetworkId.trim().isEmpty &&
        settings.zmetaTargetZt.trim().isEmpty) {
      return;
    }
    _zerotierRecheckTimer = Timer.periodic(
      kZerotierRecheckInterval,
      (_) => unawaited(evaluateZerotierPath()),
    );
  }

  // ---- CoT output + emitter ingest wiring ----

  /// CoT track publisher (emit-only, defensive-only). Always exists
  /// after configure; publishTrack drops tracks itself when disabled,
  /// when the GPS origin is null (no projection), or below the floor.
  CotPublisher? _cotPublisher;

  /// CoT emitter ingest listener (RX-only). Null unless listening is
  /// enabled.
  CotListener? _cotListener;

  /// Home discovery coordinator: passive UDP 49160 announce
  /// listening + family watchers + remembered devices, merged into
  /// the one list the home page renders ([homeDevices]). Created in
  /// the constructor (or injected by tests); started by
  /// [_initHomeDiscovery]. Never null after construction.
  late final HomeDiscovery homeDiscovery;

  /// Test seam (see the constructor): an injected [HomeDiscovery].
  final HomeDiscovery? _homeDiscoveryOverride;

  /// Home-page one-tap LAN scan state (see [scanNetworkForHome]).
  bool homeScanning = false;
  String? homeScanError;

  /// Tailscale tunnel probe result (see [checkTailscale]). Null
  /// until the first check — the probe is on-demand, mirroring the
  /// Tunnels & Feeds detail screen. Runtime-only; not persisted.
  bool? tailscaleTunnelDetected;

  /// The device's own Tailscale address when the tunnel is up, else
  /// null. Runtime-only; not persisted.
  String? tailscaleDetectedAddress;

  /// Stable CoT track identity: the deterministic tracker follows a
  /// single mover, so one uid per mesh (OUTRIDE-mover-1 via the
  /// callsign contract in cot_publisher.dart).
  static const String _cotTrackId = 'mover-1';

  CotPublisherConfig _cotPublisherConfig() => CotPublisherConfig(
        enabled: settings.cotEmitEnabled,
        useMulticast: settings.cotEmitUseMulticast,
        multicastGroup: settings.cotMulticastGroup,
        multicastPort: settings.cotMulticastPort,
        takHost: settings.cotTakHost,
        takPort: settings.cotTakPort,
        callsignPrefix: settings.cotCallsignPrefix,
        staleSeconds: settings.cotStaleSeconds,
        publishFloor: settings.cotPublishFloor,
        airTypeThreshold: settings.cotAirTypeThreshold,
      );

  static bool _samePublisherConfig(CotPublisherConfig a, CotPublisherConfig b) =>
      a.enabled == b.enabled &&
      a.useMulticast == b.useMulticast &&
      a.multicastGroup == b.multicastGroup &&
      a.multicastPort == b.multicastPort &&
      a.takHost == b.takHost &&
      a.takPort == b.takPort &&
      a.callsignPrefix == b.callsignPrefix &&
      a.staleSeconds == b.staleSeconds &&
      a.publishFloor == b.publishFloor &&
      a.airTypeThreshold == b.airTypeThreshold;

  /// Configure-generation counter: the CoT setters (and applySettings)
  /// fire-and-forget [_configureCot], so a rapid ON→OFF toggle can
  /// interleave two configures across the socket awaits and strand a
  /// live socket on a detached listener. Each call takes a generation
  /// number; a stale generation bails before touching state and tears
  /// down any socket it started mid-await.
  int _cotConfigureGen = 0;

  /// (Re)build the publisher and listener from settings. Called from
  /// applySettings, from the CoT setters, and after the persisted
  /// settings load on cold start. The publisher's projection is
  /// refreshed per track publish (the GPS origin can arrive or change
  /// after configure time); the listener socket starts/stops here.
  Future<void> _configureCot() async {
    final gen = ++_cotConfigureGen;
    // Rebuild the publisher only when ITS config changed: unrelated
    // edits (listener radius, prefix, ...) used to dispose it, which
    // reset the 1 Hz throttle and dropped the TAK connection.
    final pubCfg = _cotPublisherConfig();
    final oldPub = _cotPublisher;
    if (oldPub == null || !_samePublisherConfig(oldPub.config, pubCfg)) {
      oldPub?.dispose();
      _cotPublisher = CotPublisher(config: pubCfg);
    }
    // Eager TAK connect: the link state should be known at configure
    // time (cold start, toggle-on), not only on first track publish.
    // Fire-and-forget — a dead server must never break settings apply;
    // the backoff inside connectNow paces the retries.
    if (settings.cotEmitEnabled) {
      unawaited(_cotPublisher?.connectNow());
    }
    final listener = _cotListener;
    // The listen socket serves both ingest paths: PREDATOR-style
    // emitters and AryaOS cooperative tracks. Either toggle holds
    // the socket open; each collection gates on its own flag.
    if (settings.cotListenEnabled ||
        settings.aryaosEnabled ||
        settings.sparrowEnabled) {
      final configChanged = listener == null ||
          listener.config.emitterPrefix != settings.cotEmitterPrefix ||
          listener.config.coincidenceRadiusM !=
              settings.cotCoincidenceRadiusM ||
          listener.config.multicastGroup !=
              settings.cotListenMulticastGroup ||
          listener.config.multicastPort != settings.cotListenMulticastPort ||
          listener.config.windowSeconds != settings.cotListenWindowSeconds ||
          listener.config.cooperativeEnabled != settings.aryaosEnabled ||
          listener.config.sparrowEnabled != settings.sparrowEnabled ||
          listener.config.emitterEnabled != settings.cotListenEnabled ||
          listener.config.allowedSources.join(',') !=
              CotListenerConfig.parseSources(settings.trustedSources)
                  .join(',');
      if (configChanged) {
        await _cotListener?.stop();
        // A newer configure may have superseded us across the stop
        // await — never install a listener on a stale generation.
        if (gen != _cotConfigureGen) return;
        _cotListener = CotListener(
          config: CotListenerConfig(
            enabled: true,
            multicastGroup: settings.cotListenMulticastGroup,
            multicastPort: settings.cotListenMulticastPort,
            windowSeconds: settings.cotListenWindowSeconds,
            emitterPrefix: settings.cotEmitterPrefix,
            coincidenceRadiusM: settings.cotCoincidenceRadiusM,
            allowedSources:
                CotListenerConfig.parseSources(settings.trustedSources),
            cooperativeEnabled: settings.aryaosEnabled,
            sparrowEnabled: settings.sparrowEnabled,
            emitterEnabled: settings.cotListenEnabled,
          ),
          // Skydio P1: friendly-platform ingest rides the SAME
          // socket. The matcher reads the live friendly registry, so
          // registry edits apply without a listener rebuild.
          platformMatcher: (callsign, uid, type) =>
              airframes.registry.match(
                  callsign: callsign.isEmpty ? null : callsign,
                  uid: uid.isEmpty ? null : uid) !=
              null,
        );
      }
      if (gen != _cotConfigureGen) return;
      final l = _cotListener!;
      if (!l.isListening) {
        // (Re)try the bind when the listener has no live socket: a
        // previous bind failure (see CotListener.lastError) must not
        // leave a permanently dead listener behind.
        try {
          // A failed bind must not break settings apply — the socket
          // is best-effort; detection authority is untouched.
          await l.start();
        } catch (_) {}
        if (gen != _cotConfigureGen && !identical(l, _cotListener)) {
          // Superseded while starting AND the newer generation
          // replaced this listener: tear down our orphan. If the
          // newer generation reuses [l], it owns it — stopping it here
          // would silently kill the live listener.
          await l.stop();
        }
      }
    } else if (listener != null) {
      await listener.stop();
      if (gen == _cotConfigureGen) _cotListener = null;
    }
  }

  /// Emit toggle: rebuild the publisher so the new config takes
  /// effect immediately.
  Future<void> setCotEmitEnabled(bool v) async {
    settings.cotEmitEnabled = v;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  /// Listen toggle: start/stop the multicast ingest socket.
  Future<void> setCotListenEnabled(bool v) async {
    settings.cotListenEnabled = v;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  /// AryaOS cooperative-track toggle (EXPERIMENTAL): shares the
  /// CoT listen socket; corroboration-only, receive-only.
  Future<void> setAryaosEnabled(bool v) async {
    settings.aryaosEnabled = v;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  Future<void> setSparrowEnabled(bool v) async {
    settings.sparrowEnabled = v;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  // ---- Cooperative UDP feeds + ADOS (EXPERIMENTAL) --------------
  final CooperativeFeedStore cooperativeFeedStore =
      CooperativeFeedStore();
  late final CooperativeFeedService cooperativeFeed =
      CooperativeFeedService(cooperativeFeedStore)
        ..onUpdate = () {
          if (!_disposed) notifyListeners();
        };
  AdosFeed? _adosFeed;
  AdosFeed? get adosFeed => _adosFeed;

  Future<void> _configureCooperativeFeeds() async {
    await cooperativeFeed.configure({
      if (settings.airspaceEnabled) CoopFeed.airspace,
      if (settings.remoteIdSentinelEnabled)
        CoopFeed.remoteIdSentinel,
    });
  }

  Future<void> setAirspaceEnabled(bool v) async {
    settings.airspaceEnabled = v;
    await _saveSettings();
    await _configureCooperativeFeeds();
    notifyListeners();
  }

  Future<void> setRemoteIdSentinelEnabled(bool v) async {
    settings.remoteIdSentinelEnabled = v;
    await _saveSettings();
    await _configureCooperativeFeeds();
    notifyListeners();
  }

  int _adosConfigureGen = 0;

  Future<void> _configureAdos() async {
    final gen = ++_adosConfigureGen;
    _adosFeed?.stop();
    _adosFeed = null;
    if (!settings.adosEnabled) return;
    final key = await AdosFeed.loadKey();
    // Generation guard (review B2): overlapping configures must
    // not strand an orphan poller holding the key.
    if (_disposed || gen != _adosConfigureGen ||
        !settings.adosEnabled) {
      return;
    }
    _adosFeed = AdosFeed(host: settings.adosHost, apiKey: key)
      ..onUpdate = () {
        if (!_disposed) notifyListeners();
      }
      ..start();
  }

  Future<void> setAdosEnabled(bool v) async {
    settings.adosEnabled = v;
    await _saveSettings();
    await _configureAdos();
    notifyListeners();
  }

  Future<void> setAdosHost(String v) async {
    settings.adosHost = v
        .trim()
        .replaceFirst(RegExp(r'^https?://'), '')
        .replaceAll(RegExp(r'/.*$'), '');
    await _saveSettings();
    await _configureAdos();
    notifyListeners();
  }

  /// API key goes to secure storage only — never settings JSON.
  Future<void> setAdosApiKey(String v) async {
    await AdosFeed.saveKey(v);
    await _configureAdos();
    notifyListeners();
  }

  MayaraFeed? _mayaraFeed;
  MayaraFeed? get mayaraFeed => _mayaraFeed;

  void _configureMayara() {
    _mayaraFeed?.stop();
    _mayaraFeed = null;
    if (!settings.mayaraEnabled) return;
    _mayaraFeed = MayaraFeed(
      host: settings.mayaraHost,
      simulated: settings.simulatedMode,
      simOriginProvider: () {
        final o = gpsOrigin;
        return o == null ? null : (lat: o.lat, lon: o.lon);
      },
    )
      ..onUpdate = () {
        if (!_disposed) notifyListeners();
      }
      ..start();
  }

  Future<void> setMayaraEnabled(bool v) async {
    settings.mayaraEnabled = v;
    await _saveSettings();
    _configureMayara();
    notifyListeners();
  }

  Future<void> setMayaraHost(String v) async {
    settings.mayaraHost = MayaraFeed.sanitizeHost(v);
    await _saveSettings();
    _configureMayara();
    notifyListeners();
  }

  /// Dark-vessel cross-check for the current Mayara tracks:
  /// ARPA tracks with no matching fresh AIS identity (AryaOS
  /// lane) are dark candidates — corroboration wording only,
  /// never an identification. Unchecked unless the AIS source
  /// is enabled AND its listener socket is actually bound and
  /// listening, so a radar-only (or deaf) setup never labels
  /// everything dark.
  Map<String, ({MayaraIdentityMatch match, String? identityClaim})>
      get mayaraIdentityMatches {
    final feed = _mayaraFeed;
    if (feed == null) return const {};
    final listener = _cotListener;
    return classifyMayaraTracks(
      feed.tracks,
      [
        if (listener != null)
          for (final t in listener.cooperativeTracks)
            if (t.source == AryaSource.ais)
              MayaraCooperativePosition(
                lat: t.lat,
                lon: t.lon,
                time: t.time,
                identityClaim: t.identityClaim ?? t.displayName,
              ),
      ],
      cooperativeSourceEnabled:
          settings.aryaosEnabled && (listener?.isListening ?? false),
      now: DateTime.now(),
    );
  }

  // ---- ZMeta core setup (v0.30.1, Tunnels & Feeds) ----------------
  // Small setters for the ZMeta detail screen, mirroring the CoT
  // setters above. Settings still owns the full ZMeta section; this
  // screen only surfaces the core fields (host, port, enable toggle)
  // and the join flow.

  /// ZMeta export toggle. Re-runs the timer setup so the heartbeat
  /// and path re-checks start/stop with export, and re-evaluates the
  /// tunnel paths when export turns on.
  Future<void> setZmetaEnabled(bool v) async {
    settings.zmetaEnabled = v;
    await _saveSettings();
    _configureZmetaTimers();
    notifyListeners();
  }

  /// ZMeta gateway host (manual UDP path). Blank keeps the current
  /// value; the join flow sets this from the hub target instead.
  Future<void> setZmetaHost(String v) async {
    final t = v.trim();
    if (t.isNotEmpty) settings.zmetaHost = t;
    await _saveSettings();
    notifyListeners();
  }

  /// ZMeta gateway UDP port, clamped to 1–65535.
  Future<void> setZmetaPort(int v) async {
    settings.zmetaPort = v.clamp(1, 65535);
    await _saveSettings();
    notifyListeners();
  }

  /// Apply a completed invite-code join (same branch logic as
  /// Settings._joinNetwork, shared so the ZMeta detail screen's
  /// "Join via invite code" button lands exactly the same state).
  /// Export stays OFF — the operator still toggles it on explicitly.
  /// Persists, re-runs the timer setup, and re-evaluates the paths.
  Future<void> applyZmetaJoin({
    required String platformId,
    required String linkMode,
    required String host,
    required int port,
    String ingestUrl = '',
    String ingestFp = '',
    String zerotierNetworkId = '',
    String zerotierNodeId = '',
    String zerotierIp = '',
    String zerotierIpStatus = '',
    bool zerotierIpConfirmed = false,
    String zerotierTarget = '',
  }) async {
    settings.zmetaPlatformId = platformId;
    settings.zmetaJoinedPlatformId = platformId;
    settings.zmetaTransport = linkMode;
    if (linkMode == 'zerotier') {
      // ZeroTier: host/port come from the hub's ZT target. The ingest
      // URL/fp the redeem returned are KEPT — the Cloudflare
      // auto-path can use them as a fallback if the tunnel is down.
      final ztTarget = zmetaParseTarget(zerotierTarget);
      if (ztTarget != null) {
        settings.zmetaHost = ztTarget.host;
        settings.zmetaPort = ztTarget.port;
      }
      settings.zerotierNetworkId = zerotierNetworkId;
      settings.zerotierNodeId = zerotierNodeId;
      settings.zerotierIp = zerotierIp;
      settings.zerotierIpStatus = zerotierIpStatus;
      settings.zerotierIpConfirmed = zerotierIpConfirmed;
      settings.zmetaTargetZt = zerotierTarget;
      settings.zmetaIngestUrl = ingestUrl;
      settings.zmetaIngestFp = ingestFp;
    } else if (linkMode == 'https') {
      // HTTPS ingest: the URL + secure-storage token are the link.
      settings.zmetaIngestUrl = ingestUrl;
      settings.zmetaIngestFp = ingestFp;
      // A fresh HTTPS join replaces any earlier ZeroTier join.
      settings.zerotierNetworkId = '';
      settings.zerotierNodeId = '';
      settings.zerotierIp = '';
      settings.zerotierIpStatus = '';
      settings.zerotierIpConfirmed = false;
      settings.zmetaTargetZt = '';
    } else {
      if (host.isNotEmpty && port > 0) {
        settings.zmetaHost = host;
        settings.zmetaPort = port;
      }
      settings.zmetaIngestUrl = '';
      settings.zmetaIngestFp = '';
      settings.zerotierNetworkId = '';
      settings.zerotierNodeId = '';
      settings.zerotierIp = '';
      settings.zerotierIpStatus = '';
      settings.zerotierIpConfirmed = false;
      settings.zmetaTargetZt = '';
    }
    await _saveSettings();
    _configureZmetaTimers();
    unawaited(evaluateWireguardPath());
    notifyListeners();
  }

  // ---- Fleet auto-mesh (v0.28.0) ----------------------------------
  // Automatic EUD-to-EUD meshing: one fleet per 4-digit PIN, beacons
  // on 239.2.3.2:6970, per-pair X25519 session keys. The service
  // owns the socket lifecycle; AppState owns the service lifecycle
  // alongside CotPublisher/CotListener and wires peer observations
  // into the shared sensor-observation store (corroboration-only,
  // exactly like local sensor-bus observations — the RF tripwire
  // stays detection authority and a peer can never create a track
  // alone or veto one).

  FleetService? _fleetService;

  /// The fleet service, created lazily. Creating it does no I/O —
  /// the socket starts in [_initFleet] (remembered fleet) or
  /// [ensureFleetListening] (Fleet screen opened).
  FleetService get fleetService => _fleetService ??= FleetService(
        hasSilvus: () => hasLiveSilvus,
        callsignPrefix: () => settings.cotCallsignPrefix,
        onPeerObservation: _ingestPeerObservation,
        onChanged: () {
          if (!_disposed) notifyListeners();
        },
      );

  /// True when a live Silvus radio is attached: a non-sim poller
  /// whose last poll is fresh (< 10 s) and error-free. This is the
  /// same liveness the dashboard radio card shows; the fleet role
  /// label (SENSING vs FUSION PEER) follows it live.
  bool get hasLiveSilvus {
    final now = DateTime.now();
    for (final p in _pollers) {
      if (p.config.driverId != 'silvus') continue;
      final last = p.status.lastPoll;
      if (last == null) continue;
      if (p.status.error != null) continue;
      if (now.difference(last).inSeconds < 10) return true;
    }
    return false;
  }

  /// Cold-start fleet init: load the remembered record; if one
  /// exists, start listening + beaconing so the fleet auto-rejoins
  /// on sight. Never throws.
  Future<void> _initFleet() async {
    try {
      await fleetService.init();
      if (fleetService.inFleet) {
        await fleetService.start();
      }
    } catch (_) {}
  }

  /// Start fleet listening (called when the Fleet screen opens).
  /// Idempotent; never throws.
  Future<void> ensureFleetListening() async {
    try {
      await fleetService.start();
    } catch (_) {}
  }

  /// Joined members (this device excluded), freshest first.
  List<FleetPeer> get fleetPeers => fleetService.peers;

  /// Fleets heard but not joined.
  List<FleetHeard> get fleetHeardFleets => fleetService.heardFleets;

  /// Dashboard fleet chip text: `FLEET 3 · 2 SENSING` or
  /// `NOT IN A FLEET`.
  String get fleetSummary => fleetService.summary;

  bool get inFleet => fleetService.inFleet;

  bool get fleetListening => fleetService.isRunning;

  /// Create a fleet with a 4-digit PIN (lead). Throws
  /// [ArgumentError] on a malformed PIN.
  Future<FleetRecord> createFleet(String pin) async {
    final rec = await fleetService.createFleet(pin);
    notifyListeners();
    return rec;
  }

  /// Join a heard fleet with its 4-digit PIN. False = wrong PIN /
  /// timeout / no answer (UI shows only "Wrong PIN — try again").
  Future<bool> joinFleet(FleetHeard heard, String pin) async {
    final ok = await fleetService.joinFleet(heard, pin);
    notifyListeners();
    return ok;
  }

  /// Forget the fleet: deletes the record AND the secure-storage
  /// key, stops beaconing, drops all peers.
  Future<void> forgetFleet() async {
    await fleetService.forgetFleet();
    notifyListeners();
  }

  /// A peer's decrypted sensor observation joins the shared
  /// observation store (bounded at 500, like the camera path).
  /// Corroboration/display only — it never reaches the tripwire,
  /// the tracker, or the merger as a detection, and it is never
  /// re-exported to ZMeta (it is another EUD's observation).
  void _ingestPeerObservation(SensorObservation obs) {
    sensorObservations.add(obs);
    if (sensorObservations.length > 500) {
      sensorObservations.removeRange(0, sensorObservations.length - 500);
    }
  }

  // --- Fleet chat (EXPERIMENTAL) ------------------------------------
  // Text chat over the auto-mesh: the fleet channel (every message
  // out to all team members) plus 1:1 DMs. Each copy is encrypted
  // with the recipient's pairwise session key — no group key, no
  // cloud, no external service. History is in-memory only and is
  // lost on restart (v1). Design note:
  // `research_notes/outride-fleet-chat.md`.
  //
  // Additive only: the chat service is created lazily like the
  // fleet service, owns its own UDP listener, and is stopped in
  // [dispose] next to the fleet service.

  FleetChatService? _fleetChatService;

  /// The fleet chat service, created lazily. Creating it does no
  /// I/O — the hub listener starts in [startFleetChat].
  FleetChatService get fleetChatService =>
      _fleetChatService ??= FleetChatService(
        ownNodeId: () async {
          final id = fleetService.record?.nodeId;
          if (id == null) throw StateError('not in a fleet');
          return id;
        },
        ownCallsign: () => fleetService.callsign,
        fleetId: () => fleetService.record?.fleetId,
        inFleet: () => fleetService.inFleet,
        peers: () => fleetService.peers,
        // Known wart (see the design note): session keys are read
        // through the test-hook getter, which returns a copy — the
        // service always reads them fresh and never caches them.
        // A production `sessionKeyFor(nodeId)` accessor on
        // FleetService is the follow-up.
        sessions: () => fleetService.sessionsForTest,
        onChanged: () {
          if (!_disposed) notifyListeners();
        },
      );

  /// Test-only: replace the chat service (e.g. with one wired to a
  /// fake mesh) so widget tests can drive a successful send without
  /// real fleet peers. Disposes the previous service, if any.
  @visibleForTesting
  set fleetChatServiceForTest(FleetChatService service) {
    _fleetChatService?.dispose();
    _fleetChatService = service;
  }

  /// Start fleet chat (called when the chat screen opens).
  /// Idempotent; never throws. On web this is a no-op — there is
  /// no mesh there, and the chat screen shows the simulated /
  /// no-fleet state instead of crashing.
  Future<void> startFleetChat() async {
    try {
      await fleetChatService.start();
    } catch (_) {}
  }

  /// Messages on the fleet channel, oldest first.
  List<FleetChatMessage> get fleetChannelMessages =>
      fleetChatService.messagesFor(fleetChatThreadFleet);

  /// Messages in the DM thread with [peerNodeId], oldest first.
  List<FleetChatMessage> dmMessages(String peerNodeId) =>
      fleetChatService.messagesFor(fleetChatDmThread(peerNodeId));

  /// Unread count for a thread (`'fleet'` or `'dm:<node id>'`).
  int chatUnread(String threadId) => fleetChatService.unreadCount(threadId);

  /// Tell the chat service which thread the UI currently shows
  /// (null for the thread list). Opens the thread and clears its
  /// unread count.
  void openChatThread(String? threadId) =>
      fleetChatService.openThread(threadId);

  /// Send [text] to the fleet channel — every team member.
  Future<FleetChatSendResult> sendFleetChatMessage(String text) async {
    final result = await fleetChatService.sendFleet(text);
    notifyListeners();
    return result;
  }

  /// Send [text] as a DM to one peer.
  Future<FleetChatSendResult> sendDmChatMessage(
      String peerNodeId, String text) async {
    final result = await fleetChatService.sendDm(peerNodeId, text);
    notifyListeners();
    return result;
  }

  /// Manually retry a failed (or partial) message.
  Future<void> retryChatMessage(String threadId, String messageId) async {
    await fleetChatService.retryMessage(threadId, messageId);
    notifyListeners();
  }

  // ---- Skydio integration (P1–P3) --------------------------------

  /// One-time wiring: BLE advertisements tap into the Remote ID
  /// receiver, and fresh RID data refreshes the UI. Called from the
  /// constructor; assignments are idempotent.
  void _wireSkydio() {
    wifi.ble.advertisementHook = remoteId.onBleAdvertisement;
    remoteId.onUpdate = () {
      _foldAirframeEvidence();
      notifyListeners();
    };
  }

  /// Push the persisted Skydio settings into the live services:
  /// parse the friendly registry (records re-match immediately) and
  /// arm/disarm the Remote ID receiver. Called at boot (after the
  /// persisted settings land) and on every settings save.
  void _applySkydioSettings() {
    airframes.registry = FriendlyRegistry.parse(settings.friendlySerials);
    airframes.rematchAll();
    // The Wi-Fi poll rides the outride/wifi_sense channel, which
    // only exists on Android; elsewhere the poll is a caught no-op
    // (MissingPluginException) and BLE remains the receive path.
    remoteId.setEnabled(settings.remoteIdEnabled, wifiCapable: true);
  }

  /// Remote ID toggle (Settings switch applies immediately, like the
  /// CoT listen toggle).
  Future<void> setRemoteIdEnabled(bool v) async {
    settings.remoteIdEnabled = v;
    await _saveSettings();
    _applySkydioSettings();
    notifyListeners();
  }

  /// Live airframe records, freshest first (Tracking overlay +
  /// Drone tab).
  List<AirframeRecord> get airframeRecords => airframes.records;

  /// Live friendly ground tracks (PRC-163 PLI via TAK/CoT),
  /// freshest first (Tracking overlay only — never the Drone tab).
  /// Display-only, like [airframeRecords].
  List<GroundTrackRecord> get groundTrackRecords => airframes.groundRecords;

  /// Projection origin for lat/lon overlays: the GPS origin when
  /// set; in simulated mode only, the sim feed's demo anchor when
  /// no origin is set (so sim ground tracks can render). Live mode
  /// never invents an origin.
  GpsOrigin? get displayOrigin =>
      gpsOrigin ??
      (settings.simulatedMode
          ? GpsOrigin(
              lat: SimGroundFeed.demoOriginLat,
              lon: SimGroundFeed.demoOriginLon)
          : null);

  /// Live Remote ID contacts, freshest first.
  List<RidContact> get ridContacts => remoteId.contacts;

  /// Route platform observations into the classifier BY DOMAIN:
  /// ground observations become ground tracks, never airframes
  /// (the PRC-163 rule — a dismount is not a drone).
  void _foldPlatformObservations(List<PlatformObservation> observations) {
    for (final p in observations) {
      if (p.isGround) {
        airframes.observeCotGround(CotGroundEvidence(
          uid: p.uid,
          callsign: p.callsign,
          cotType: p.type,
          lat: p.lat,
          lon: p.lon,
          time: p.time,
          courseDeg: p.courseDeg,
          speedMps: p.speedMps,
          batteryPct: p.batteryPct,
        ));
      } else {
        airframes.observeCotPlatform(CotPlatformEvidence(
          uid: p.uid,
          callsign: p.callsign,
          cotType: p.type,
          lat: p.lat,
          lon: p.lon,
          time: p.time,
          haeM: p.haeM,
          courseDeg: p.courseDeg,
          speedMps: p.speedMps,
          batteryPct: p.batteryPct,
        ));
      }
    }
  }

  /// Sim-only friendly-ground feed + its private listener
  /// (v0.23.0): sim dismount PLI runs through the real CoT parse
  /// path, so the demo is the production path with a fake radio.
  SimGroundFeed? _simGroundFeed;
  CotListener? _simGroundListener;
  DateTime? _lastSimGroundTick;

  /// Simulated-mode ground tracks: two dismounts carrying "163s"
  /// walking the sim field. Inert in live mode.
  void _foldSimGround() {
    if (!settings.simulatedMode) return;
    final origin = displayOrigin;
    if (origin == null) return;
    final feed = _simGroundFeed ??= SimGroundFeed();
    final listener = _simGroundListener ??= CotListener(
      config: const CotListenerConfig(enabled: true, windowSeconds: 60),
      // Ground events enter by their a-f-G type; the matcher stays
      // shut so nothing else can sneak into the sim collection.
      platformMatcher: (_, __, ___) => false,
    );
    final now = DateTime.now();
    final last = _lastSimGroundTick;
    _lastSimGroundTick = now;
    var dt = last == null ? 1.0 : now.difference(last).inMilliseconds / 1000.0;
    if (dt <= 0) dt = 1.0;
    // A backgrounded app must not teleport the patrol on resume.
    if (dt > 5) dt = 5;
    for (final xml in feed.tick(
        dt: dt, originLat: origin.lat, originLon: origin.lon, now: now)) {
      listener.handleDatagram(utf8.encode(xml), now.toUtc());
    }
    _foldPlatformObservations(listener.platformObservations);
  }

  /// Fold the latest platform/RID/mesh evidence into the airframe
  /// classifier. Runs on the 1 Hz watchdog and on RID updates.
  /// Display-only: nothing here touches detection state.
  void _foldAirframeEvidence() {
    final listener = _cotListener;
    if (listener != null && settings.cotListenEnabled) {
      _foldPlatformObservations(listener.platformObservations);
    }
    _foldSimGround();
    if (remoteId.enabled) {
      for (final c in remoteId.contacts) {
        final serial = c.serial;
        if (serial == null || serial.isEmpty) continue;
        airframes.observeRid(RidEvidence(
          serial: serial,
          time: c.lastSeen ?? DateTime.now(),
          lat: c.lat,
          lon: c.lon,
          altM: c.altGeoM,
          operatorLat: c.operatorLat,
          operatorLon: c.operatorLon,
          operatorLocationType: c.operatorLocationType,
          courseDeg: c.directionDeg,
          speedMps: c.speedHorizontalMps,
        ));
      }
    }
    // Class A evidence: a registry-matched mesh node carrying fresh
    // link samples. Motion = field-local position change since the
    // last fold (the trail updates only here, so a parked node
    // settles to not-moving instead of re-reporting its last jump).
    if (airframes.registry.isNotEmpty) {
      final health = nodeHealthMap;
      final origin = gpsOrigin;
      for (final n in effectiveNodes.values) {
        final cs = n.callsign;
        if (cs == null || cs.isEmpty) continue;
        if (airframes.registry.entryForCallsign(cs) == null) continue;
        final h = health[n.nodeId] ?? NodeHealthStatus.unknown;
        final hasLinks = h == NodeHealthStatus.ok ||
            h == NodeHealthStatus.degraded;
        final prev = _nodePosTrail[n.nodeId];
        var moved = false;
        if (prev != null) {
          final dx = n.x - prev.x;
          final dy = n.y - prev.y;
          moved = dx * dx + dy * dy > 15 * 15 ||
              (n.height - prev.h).abs() > 2;
        }
        _nodePosTrail[n.nodeId] = (x: n.x, y: n.y, h: n.height);
        double? lat = n.lat;
        double? lon = n.lon;
        if ((lat == null || lon == null) && origin != null) {
          final geo =
              GeoProjection(originLat: origin.lat, originLon: origin.lon)
                  .metersToLatLon(n.x, n.y);
          lat = geo.lat;
          lon = geo.lon;
        }
        airframes.observeMeshNode(
          nodeCallsign: cs,
          hasLinkMetrics: hasLinks && !settings.simulatedMode,
          moving3d: moved,
          time: DateTime.now(),
          lat: lat,
          lon: lon,
        );
      }
    }
    airframes.prune(DateTime.now());
  }

  /// Emit-destination selector: true = UDP multicast, false = TAK
  /// Server TCP.
  Future<void> setCotEmitUseMulticast(bool v) async {
    settings.cotEmitUseMulticast = v;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  Future<void> setCotTakHost(String v) async {
    settings.cotTakHost = v;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  Future<void> setCotTakPort(int v) async {
    settings.cotTakPort = v.clamp(1, 65535);
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  Future<void> setCotStaleSeconds(int v) async {
    settings.cotStaleSeconds = v.clamp(5, 300);
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  Future<void> setCotPublishFloor(double v) async {
    settings.cotPublishFloor = v.clamp(0.0, 1.0);
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  Future<void> setCotEmitterPrefix(String v) async {
    if (v.isNotEmpty) settings.cotEmitterPrefix = v;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  Future<void> setCotCoincidenceRadiusM(double v) async {
    settings.cotCoincidenceRadiusM = v.clamp(5.0, 500.0);
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  /// Emit callsign/uid prefix (default 'OUTRIDE-'). Must be
  /// non-empty with no whitespace; invalid input keeps the current
  /// value.
  Future<void> setCotCallsignPrefix(String v) async {
    final t = v.trim();
    if (t.isNotEmpty && !RegExp(r'\s').hasMatch(t)) {
      settings.cotCallsignPrefix = t;
    }
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  /// Air-type confidence threshold (0..1, default 0.5): a type guess
  /// naming an airframe class at or above this emits `a-u-A`.
  Future<void> setCotAirTypeThreshold(double v) async {
    settings.cotAirTypeThreshold = v.clamp(0.0, 1.0);
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  // ---- Chat harness setters (v0.32.0) ---------------------------
  // One small setter per detector/alert field, following the CoT /
  // ZMeta setter pattern (clamp, persist, notify). The Settings
  // screen saves the whole object via applySettings; the chat
  // harness (and any future UI) changes one field at a time through
  // these — never by mutating settings directly, and never through
  // applySettings, which stops polling and clears events/history.
  // The tripwire reads the live values on the next poll, so a
  // threshold change applies going forward; it never rewrites a
  // detection that already fired.

  /// RF dip threshold, dB (default 6.0, clamped 3..12 like the
  /// Settings screen's Wi-Fi clamp).
  Future<void> setDipThreshold(double v) async {
    settings.dipThreshold = v.clamp(3.0, 12.0);
    await _saveSettings();
    notifyListeners();
  }

  /// Wi-Fi dip threshold, dB (default 6.0, clamped 3..12 — the
  /// Settings screen clamp).
  Future<void> setWifiDipThresholdDb(double v) async {
    settings.wifiDipThresholdDb = v.clamp(3.0, 12.0);
    wifi.dipThresholdDb = settings.wifiDipThresholdDb;
    await _saveSettings();
    notifyListeners();
  }

  /// Confirm polls (default 2, clamped 1..5).
  Future<void> setConfirmPolls(int v) async {
    settings.confirmPolls = v.clamp(1, 5);
    await _saveSettings();
    notifyListeners();
  }

  /// Baseline window, seconds (default 120, clamped 30..600).
  Future<void> setBaselineWindow(int v) async {
    settings.baselineWindow = v.clamp(30, 600);
    await _saveSettings();
    notifyListeners();
  }

  /// Poll interval, seconds (default 0.25, clamped 0.1..60).
  Future<void> setPollInterval(double v) async {
    settings.pollInterval = v.clamp(0.1, 60.0);
    await _saveSettings();
    notifyListeners();
  }

  /// Audible + haptic alerts on/off. Deterministic set-variant of
  /// [toggleAlerts] so chat ("turn alerts on") never flips blind.
  /// Deliberately NOT persisted (like toggleAlerts): every launch
  /// starts armed.
  void setAlertsEnabled(bool v) {
    if (alertsEnabled == v) return;
    alertsEnabled = v;
    notifyListeners();
  }

  /// Phone-only tier master switch.
  Future<void> setPhoneTierEnabled(bool v) async {
    settings.phoneTierEnabled = v;
    await _saveSettings();
    notifyListeners();
  }

  /// Device-signature library master switch.
  Future<void> setDeviceSignaturesEnabled(bool v) async {
    settings.deviceSignaturesEnabled = v;
    await _saveSettings();
    notifyListeners();
  }

  /// Whether the embedded disturbance classifier loaded. The chat
  /// harness reads this through its classifier seam; the model is
  /// absent (null) when the asset is missing.
  bool get aiModelAvailable => _classifier != null;

  /// Restore a previous GPS origin (chat-harness undo for
  /// setGpsOriginHere). Persists like the original save.
  Future<void> restoreGpsOrigin(GpsOrigin? previous) async {
    gpsOrigin = previous;
    await _saveGpsOrigin();
    notifyListeners();
  }

  /// Listen-side multicast group (default 239.2.3.1).
  Future<void> setCotListenMulticastGroup(String v) async {
    final t = v.trim();
    if (t.isNotEmpty) settings.cotListenMulticastGroup = t;
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  /// Listen-side multicast port (default 6969).
  Future<void> setCotListenMulticastPort(int v) async {
    settings.cotListenMulticastPort = v.clamp(1, 65535);
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  /// Ingest observation window in seconds (clamped 10..600).
  Future<void> setCotListenWindowSeconds(int v) async {
    settings.cotListenWindowSeconds = v.clamp(10, 600);
    await _saveSettings();
    await _configureCot();
    notifyListeners();
  }

  /// Push the fused track to CoT output. Fire-and-forget: the service
  /// drops tracks when disabled, unanchored (null projection), or
  /// below the publish floor, and never throws out of the transport
  /// path.
  void _publishCotTrack(TrackEstimate t) {
    final pub = _cotPublisher;
    if (pub == null) return;
    final origin = gpsOrigin;
    // Nullable projection: exists-but-unanchored means skip sending,
    // exactly what the service does on a null projection.
    pub.projection = origin == null
        ? null
        : GeoProjection(originLat: origin.lat, originLon: origin.lon);
    final conf = trackConfidence;
    unawaited(pub.publishTrack(CotTrackInput(
      trackId: _cotTrackId,
      xEast: t.x,
      yNorth: t.y,
      headingDeg: t.headingDeg ?? 0.0,
      speedMps: t.speedMps ?? 0.0,
      sizeLabel: t.sizeClass,
      // TrackEstimate carries no calibrated size confidence: 0.5 is a
      // DOCUMENTED fixed default — "heuristic estimate, not a
      // measurement" (the integration spec's fixed-defaults rule).
      sizeConfidence: 0.5,
      typeGuess: t.typeGuess,
      typeConfidence: t.typeConfidence,
      inboundOutbound: t.relation,
      confidence: conf?.displayed ?? 0.0,
      // TrackEstimate has no position-uncertainty field: 15.0 m is a
      // DOCUMENTED fixed default (single-mover tripwire fix, no
      // stated error) — feeds the CoT ce/le elements.
      positionUncertaintyM: 15.0,
    )));
  }

  /// Emitter-mover coincidences for the merger: upgrade-only,
  /// freshness-weighted, never subtractive (the service emits boost
  /// >= 0 only — no subtraction logic here by design).
  List<GatedCorroboration> _emitterCoincidences(
      DateTime now, TrackEstimate t) {
    final out = <GatedCorroboration>[];
    if (!settings.cotListenEnabled) return out;
    final listener = _cotListener;
    final origin = gpsOrigin;
    if (listener == null || origin == null) return out;
    final geo = GeoProjection(originLat: origin.lat, originLon: origin.lon)
        .metersToLatLon(t.x, t.y);
    for (final h in listener.checkCoincidence(
        [TrackPosition(id: _cotTrackId, lat: geo.lat, lon: geo.lon)],
        now)) {
      out.add(GatedCorroboration(
        sensorId: 'cot-emitter:${h.emitterCallsign}',
        boost: h.boost, // 0.10, upgrade-only
        gateWeight: h.freshness01,
        note: 'RF emitter ${h.emitterCallsign} coincident with track '
            '(${h.distanceM.toStringAsFixed(0)}m) — consistent with, '
            'not confirmed',
      ));
    }
    return out;
  }

  /// AryaOS cooperative-broadcast coincidences (EXPERIMENTAL).
  /// Same upgrade-only contract as [_emitterCoincidences]: a fresh
  /// ADS-B/AIS/Remote ID/DroneID broadcast coincident with the
  /// track adds a freshness-weighted boost; no broadcast, a stale
  /// broadcast, or a broadcast elsewhere adds exactly nothing.
  /// A drone serial the direct Remote ID receiver already holds is
  /// excluded so one broadcast never corroborates twice.
  List<GatedCorroboration> _cooperativeCoincidences(
      DateTime now, TrackEstimate t) {
    final out = <GatedCorroboration>[];
    final listener = _cotListener;
    final origin = gpsOrigin;
    if (origin == null) return out;
    final geo = GeoProjection(originLat: origin.lat, originLon: origin.lon)
        .metersToLatLon(t.x, t.y);
    final directSerials = <String>{};
    for (final c in remoteId.contacts) {
      final serial = c.serial?.trim().toUpperCase();
      if (serial != null && serial.isNotEmpty) {
        directSerials.add(serial);
      }
    }
    // One cooperative vote total per track, however many receivers
    // heard the same broadcast: collect candidates from every
    // cooperative lane, dedupe by identity, keep the freshest.
    final candidates = <GatedCorroboration>[];
    final seenIdentities = <String>{};
    if (listener != null &&
        (settings.aryaosEnabled || settings.sparrowEnabled)) {
      // Direct Remote ID is display/classifier only and casts no
      // merger vote; excluding its serials here is conservative
      // (lost corroboration, never double-count). Sentinel-blocked
      // identities are excluded in every lane.
      final exclude = {
        for (final serial in directSerials) 'rid:$serial',
        for (final id in cooperativeFeedStore.blockedIdentities(now))
          'rid:$id',
      };
      for (final h in listener.checkCooperativeCoincidence(
          [TrackPosition(id: _cotTrackId, lat: geo.lat, lon: geo.lon)],
          now,
          excludeDedupeKeys: exclude)) {
        final id = h.track.identityClaim?.trim().toUpperCase();
        if (id != null && id.isNotEmpty && !seenIdentities.add(id)) {
          continue;
        }
        candidates.add(GatedCorroboration(
          sensorId:
              '${h.track.feed.name}-${h.track.source.name}:${h.track.displayName}',
          boost: h.boost, // 0.10, upgrade-only
          gateWeight: h.freshness01,
          note: cooperativeEvidenceLine(h.track, h.distanceM),
        ));
      }
    }
    if (settings.airspaceEnabled ||
        settings.remoteIdSentinelEnabled) {
      final best = cooperativeFeedStore.bestCoincidence(
        lat: geo.lat,
        lon: geo.lon,
        now: now,
        radiusM: settings.cotCoincidenceRadiusM,
        excludeIdentities: {...directSerials, ...seenIdentities},
        enabledFeeds: {
          if (settings.airspaceEnabled) CoopFeed.airspace,
          if (settings.remoteIdSentinelEnabled)
            CoopFeed.remoteIdSentinel,
        },
      );
      if (best != null) {
        candidates.add(GatedCorroboration(
          sensorId:
              '${best.obs.feed.wire}:${best.obs.shownName}',
          boost: CooperativeFeedStore.boost,
          gateWeight: best.freshness01,
          note: '${best.obs.feed.label} Remote ID '
              '${best.obs.shownName} (broadcast claim) coincident '
              'with track (${best.distanceM.toStringAsFixed(0)}m) '
              '— consistent with, not confirmed',
        ));
      }
    }
    if (settings.adosEnabled && _adosFeed != null) {
      final best = _adosFeed!.bestCoincidence(
        lat: geo.lat,
        lon: geo.lon,
        now: now,
        radiusM: settings.cotCoincidenceRadiusM,
      );
      if (best != null) {
        candidates.add(GatedCorroboration(
          sensorId: 'ados-vision:${best.det.label}',
          boost: CooperativeFeedStore.boost,
          gateWeight: best.freshness01,
          note: 'ADOS vision ${best.det.label} detection '
              'coincident with track '
              '(${best.distanceM.toStringAsFixed(0)}m) — '
              'consistent with, not confirmed',
        ));
      }
    }
    if (settings.mayaraEnabled && _mayaraFeed != null) {
      // ARPA centroids are coarse (marine radar, vessel-scale):
      // 300 m floor on the coincidence radius, or a real return
      // would almost never coincide with a 50 m drone radius.
      final radius = settings.cotCoincidenceRadiusM < 300
          ? 300.0
          : settings.cotCoincidenceRadiusM;
      final best = _mayaraFeed!.bestCoincidence(
        lat: geo.lat,
        lon: geo.lon,
        now: now,
        radiusM: radius,
      );
      if (best != null) {
        final identity = mayaraIdentityMatches[best.track.key];
        candidates.add(GatedCorroboration(
          sensorId: 'mayara-arpa:${best.track.key}',
          boost: MayaraFeed.boost,
          gateWeight: best.freshness01,
          note: mayaraEvidenceLine(
            best.track,
            best.distanceM,
            match: identity?.match ?? MayaraIdentityMatch.unchecked,
            identityClaim: identity?.identityClaim,
          ),
        ));
      }
    }
    if (candidates.isEmpty) return out;
    candidates.sort((a, b) => b.gateWeight.compareTo(a.gateWeight));
    out.add(candidates.first);
    return out;
  }

  /// Evidence lines for fresh emitter observations, using the
  /// listener's own window (activeEmitters already prunes to it, so
  /// the filter below is belt-and-braces on the same window).
  /// Wording is the honesty contract: "coincident", never "confirmed",
  /// never identity.
  List<String> get emitterEvidenceLines {
    final listener = _cotListener;
    if (listener == null) return const [];
    final now = DateTime.now();
    final window = Duration(seconds: listener.config.windowSeconds);
    return [
      for (final e in listener.activeEmitters)
        if (now.difference(e.time) <= window)
          cotEmitterEvidenceLine(e.callsign),
    ];
  }

  /// Dashboard status line. Null when both paths are off — the
  /// dashboard renders nothing in that case.
  String? get cotStatusLine {
    final segs = <String>[];
    if (settings.cotEmitEnabled) {
      final dest = settings.cotEmitUseMulticast
          ? '${settings.cotMulticastGroup}:${settings.cotMulticastPort}'
          : '${settings.cotTakHost}:${settings.cotTakPort}';
      final n = _cotPublisher?.stats.tracksPublishing ?? 0;
      segs.add('CoT → $dest · $n publishing');
    }
    if (settings.cotListenEnabled) {
      final listener = _cotListener;
      // A failed bind must surface: the dashboard may not claim
      // "listening" while the socket never bound.
      final err = listener?.lastError;
      if (err != null) {
        segs.add('listening FAILED: $err');
      } else if (listener == null || !listener.isListening) {
        segs.add('listening (socket not started)');
      } else {
        // activeEmitterCount excludes future-dated observations —
        // they can never coincide, so they are not "tracked".
        final m = listener.activeEmitterCount;
        final warn = listener.warning;
        segs.add('listening ($m emitter${m == 1 ? '' : 's'} tracked'
            '${warn == null ? '' : ' · $warn'})');
      }
    }
    if (settings.aryaosEnabled) {
      final listener = _cotListener;
      final err = listener?.lastError;
      if (err != null) {
        segs.add('AryaOS listening FAILED: $err');
      } else if (listener == null || !listener.isListening) {
        segs.add('AryaOS cooperative tracks (socket not started)');
      } else {
        final m = listener
            .cooperativeCountFor(CooperativeFeed.aryaos);
        segs.add('AryaOS cooperative tracks ($m tracked, '
            'corroboration only)');
      }
    }
    if (settings.sparrowEnabled) {
      final listener = _cotListener;
      final err = listener?.lastError;
      if (err != null) {
        segs.add('Sparrow listening FAILED: $err');
      } else if (listener == null || !listener.isListening) {
        segs.add('Sparrow DroneID (socket not started)');
      } else {
        final m = listener
            .cooperativeCountFor(CooperativeFeed.sparrow);
        segs.add('Sparrow DroneID ($m tracked, corroboration only)');
      }
    }
    if (settings.airspaceEnabled) {
      final m = cooperativeFeedStore.countFor(
          CoopFeed.airspace, DateTime.now());
      segs.add('AIRSPACE ($m tracked, corroboration only)');
    }
    if (settings.remoteIdSentinelEnabled) {
      final m = cooperativeFeedStore.countFor(
          CoopFeed.remoteIdSentinel, DateTime.now());
      final flagged =
          cooperativeFeedStore.grader.flaggedIdentities.length;
      segs.add('Remote ID sentinel ($m tracked'
          '${flagged > 0 ? ', $flagged flagged advisory' : ''}, '
          'corroboration only)');
    }
    if (settings.adosEnabled) {
      segs.add(_adosFeed?.statusLine ?? 'ADOS starting');
    }
    if (settings.mayaraEnabled) {
      var seg = _mayaraFeed?.statusLine ?? 'Mayara starting';
      final dark = mayaraIdentityMatches.values
          .where((m) => m.match == MayaraIdentityMatch.darkCandidate)
          .length;
      if (dark > 0) {
        seg += ' · $dark dark candidate(s) (no AIS identity heard)';
      }
      segs.add(seg);
    }
    if (segs.isEmpty) return null;
    return segs.join(' · ');
  }

  /// One opt-in heartbeat: SYSTEM_EVENT / PLATFORM_STATUS. Same
  /// fail-closed gate as detections (non-local + unsecured = no emit),
  /// never during replay.
  Future<void> _emitZmetaHeartbeat() async {
    if (replaying) return;
    if (!_zmetaEmitAllowed()) return;
    try {
      await refreshPhoneFix();
      final platform = settings.zmetaPlatformId.trim().isEmpty
          ? 'outride-mesh-1'
          : settings.zmetaPlatformId.trim();
      final geo = _platformGeo();
      final send = _zmetaSendFn();
      await send(zmetaPlatformStatus(
        platformId: platform,
        ts: DateTime.now(),
        state: 'NOMINAL',
        nodeCount: effectiveNodes.length,
        detectionCount: events.length,
        heartbeatIntervalSec:
            settings.zmetaHeartbeatIntervalSec.clamp(15, 600),
        sensorGeo: geo,
      ));
    } catch (_) {}
  }

  /// Track-stitching specialist (tiny trained net). Starts model-less;
  /// swapped for the loaded one when the asset arrives. Without a model
  /// it simply never reports a stitch.
  TrackStitcher _stitcher = TrackStitcher.withoutModel();

  AppSettings settings = AppSettings();

  Tripwire _tripwire = Tripwire();
  final Tracker _tracker = Tracker();

  /// Current tripwire lifecycle state for one link, for the UI
  /// (the animated [TripStateIndicator]): armed → tripped →
  /// confirmed → cleared. Read-only view of [_tripwire]; the
  /// detector itself is untouched.
  TripState tripwireStateFor(String linkKey) => _tripwire.stateFor(linkKey);

  /// ARTI geometrically-gated online reference updater + guided
  /// calibration routine (adaptive_baseline_spec.md). Sits next to the
  /// tripwire, not inside it: detection stays deterministic; ARTI
  /// never suppresses an alert. Survives settings changes (anchors
  /// persist); the tripwire is re-attached on every rebuild.
  final AdaptiveBaseline _adaptive = AdaptiveBaseline();

  Tripwire _newTripwire() {
    final tw = Tripwire(config: settings.tripwireConfig);
    tw.attachAdaptiveBaseline(_adaptive);
    return tw;
  }

  /// Calibration state machine + guided routine state.
  CalibrationState calibrationState = CalibrationState.idle;
  CalibrationRecord? lastCalibration;
  String? calibrationNote;
  DateTime? _calibStartAt;
  int _calibQuietPolls = 0;
  DateTime? _lastArtiStatsAt;

  /// Bands with completed TX-power characterization
  /// (rti_imaging_weights_spec §3). 'mesh' is characterized by the
  /// guided routine; SDR bands join via [markBandCharacterized] after
  /// the lab attenuator procedure passes (per-band fade levels agree
  /// within 2 dB). Uncharacterized + deep-fade links are flagged in
  /// health so the imager never silently trusts an uncalibrated band.
  final Set<String> characterizedBands = {'mesh'};

  void markBandCharacterized(String band) {
    characterizedBands.add(band);
    notifyListeners();
  }

  /// One live poller per configured radio. Each driver polls on its own
  /// timer (an SNMP Harris radio won't keep up with a 4 Hz Silvus), and
  /// node IDs are driver-namespaced so link keys can never collide
  /// across vendors — per-link tripwire baselines stay independent.
  final List<_DriverPoller> _pollers = [];

  SimulatedDriver? _simDriver;

  /// Configured radios (persisted). In simulated mode these are ignored
  /// and a single simulated mesh runs instead.
  final List<RadioConfig> radioConfigs = [];

  /// Latest batch per poller index, for cross-driver track fusion.
  final Map<int, List<LinkSample>> _latestByPoller = {};

  bool polling = false;

  /// True only after the operator explicitly presses STOP. Fetch
  /// traffic auto-starts polling (plug-in = Fetch appears, no START
  /// press — Jeremy, Dec 16), but it must never fight an explicit
  /// STOP: traffic keeps arriving after Stop, and restarting under
  /// the operator would make STOP useless. Cleared by [start].
  bool _operatorStopped = false;

  /// Persisted settings have landed. Fetch-traffic auto-start waits
  /// for this (and [_radiosLoaded]): the simulatedMode default is
  /// LIVE, so traffic beating the async settings load would start
  /// live drivers under a persisted SIMULATED choice. Traffic
  /// repeats ~2 Hz, so waiting self-heals on the next datagram.
  bool _settingsLoaded = false;
  String? error;
  String connectionLabel = 'Idle — press Start';

  /// Audible + haptic alerts on confirmed detections and on loss of
  /// coverage. Deliberately NOT persisted: every launch starts armed, so
  /// a mute can't be forgotten across sessions.
  bool alertsEnabled = true;

  void toggleAlerts() {
    alertsEnabled = !alertsEnabled;
    notifyListeners();
  }

  DateTime _startedAt = DateTime.now();
  Timer? _watchdog;
  Coverage? _lastCoverage;
  final Map<AlertKind, DateTime> _lastAlertAt = {};

  /// How far a CLEAR verdict can be trusted right now. Recomputed on
  /// demand from radio status, link freshness, baseline resets, ARTI
  /// divergence-suspect links, fade levels, and uncalibrated bands.
  HealthReport get health {
    final now = DateTime.now();
    final lastByLink = {
      for (final e in history.entries)
        if (e.value.isNotEmpty) e.key: e.value.last,
    };
    return assessHealth(
      now: now,
      startedAt: _startedAt,
      drivers: [
        for (final p in _pollers)
          DriverHealthInput(
            driverId: p.config.driverId,
            label: p.status.label,
            pollIntervalSecs: p.config.pollInterval,
            lastPoll: p.status.lastPoll,
            error: p.status.error,
          ),
      ],
      lastByLink: lastByLink,
      staleAfter: _staleAfter,
      rebaselines: _tripwire.rebaselinedAt,
      suspectLinks: _adaptive.suspectLinkKeys,
      fadeLevels: {
        for (final e in lastByLink.entries) e.key: e.value.fadeLevel,
      },
      uncalibratedBands: _uncalibratedDeepFadeLinks(lastByLink),
    );
  }

  /// Link keys that are BOTH deep-fade and on an uncharacterized band —
  /// the imager must never silently trust these (rti_imaging_weights).
  Set<String> _uncalibratedDeepFadeLinks(
      Map<String, LinkSample> lastByLink) {
    final out = <String>{};
    for (final e in lastByLink.entries) {
      final band = bandChannelOf(e.key);
      if (!characterizedBands.contains(band) && e.value.fadeLevel < -6.0) {
        out.add(e.key);
      }
    }
    return out;
  }

  /// Dashboard radio card data, rebuilt on every poll cycle.
  List<DriverStatus> get driverStatuses =>
      [for (final p in _pollers) p.status];

  /// Status for one configured radio, or null when it has no live poller
  /// (disabled, unimplemented, or simulated mode ignoring it).
  DriverStatus? statusFor(RadioConfig c) {
    for (final p in _pollers) {
      if (identical(p.config, c)) return p.status;
    }
    return null;
  }

  /// Ambient WiFi sensing via the host device's own adapter.
  final WifiVisionService wifi = WifiVisionService();

  /// Fused field-activity level (WiFi crossings + BLE sightings).
  final FieldActivityService fieldActivity = const FieldActivityService();

  /// 802.11mc RTT ranging (Android only; graceful elsewhere).
  final WifiRttService wifiRtt = WifiRttService();

  /// Wi-Fi Aware discovery (Android only; experimental/unverified).
  final WifiAwareService wifiAware = WifiAwareService();

  /// Public refresh for screens driving manual services (RTT, Aware).
  void refresh() => notifyListeners();
  bool wifiVisionEnabled = false;

  /// Toggle the device-adapter WiFi sensor. Simulates when the app is in
  /// simulated mode; uses netsh on live Windows.
  void toggleWifiVision(bool on) {
    wifiVisionEnabled = on;
    if (on) {
      wifi.onUpdate = () => notifyListeners();
      wifi.dipThresholdDb = settings.wifiDipThresholdDb;
      wifi.start(simulate: settings.simulatedMode);
    } else {
      wifi.stop();
    }
    notifyListeners();
  }

  /// linkKey -> recent enriched samples (for charts).
  final Map<String, List<LinkSample>> history = {};
  static const maxHistory = 120;

  final List<CrossingEvent> events = [];

  // ---- Alert triage ----
  // Operator verdicts on crossing events. Keyed by [triageKeyFor]
  // (`linkKey|timestampISO`); values are [triageAcked] or
  // [triageFalseAlarm]. Triage never deletes or reclassifies an event —
  // it only records the operator's verdict for review and tuning.
  // Entries for evicted events are pruned when the event list is trimmed.
  static const triageAcked = 'acked';
  static const triageFalseAlarm = 'false_alarm';

  final Map<String, String> triage = {};

  /// Stable identity key for one crossing event.
  static String triageKeyFor(CrossingEvent e) =>
      '${e.linkKey}|${e.timestamp.toIso8601String()}';

  /// Record a triage verdict for an event; tapping the same verdict
  /// again clears it.
  void triageEvent(CrossingEvent e, String verdict) {
    final k = triageKeyFor(e);
    if (triage[k] == verdict) {
      triage.remove(k);
    } else {
      triage[k] = verdict;
    }
    notifyListeners();
  }

  /// Counts of {acked, falseAlarm, unreviewed} across the live event list.
  Map<String, int> get triageStats {
    var acked = 0;
    var falseAlarm = 0;
    for (final e in events) {
      final v = triage[triageKeyFor(e)];
      if (v == triageAcked) {
        acked++;
      } else if (v == triageFalseAlarm) {
        falseAlarm++;
      }
    }
    return {
      'acked': acked,
      'falseAlarm': falseAlarm,
      'unreviewed': events.length - acked - falseAlarm,
    };
  }

  /// Fraction of triaged events marked false alarm. Exposed for future
  /// threshold auto-tuning — the app never auto-tunes today; a human
  /// reads this number and adjusts the detector.
  double get falseAlarmRate {
    final s = triageStats;
    final triaged = s['acked']! + s['falseAlarm']!;
    if (triaged == 0) return 0.0;
    return s['falseAlarm']! / triaged;
  }

  void _pruneTriage() {
    final live = {for (final e in events) triageKeyFor(e)};
    triage.removeWhere((k, _) => !live.contains(k));
  }

  /// Live-mode node layout, field-local meters. Auto-grows with the mesh;
  /// no node-count limit. Persisted across restarts.
  final Map<String, NodePosition> nodePositions = {};

  /// Defended point, field-local meters. Persisted across restarts.
  DefendedPoint defended = DefendedPoint(x: 0, y: 0);

  /// Latest fused track; null when nothing is currently disturbed.
  TrackEstimate? track;

  /// Gated confidence verdict for the current track (research finding
  /// #2): C_display = clamp(C_RF + Σ w_s·e_s, C_RF, C_max), never
  /// subtractive, saturating at +0.35, upgrades suspended while the
  /// track is inconsistent. Null when there is no track. Display only
  /// — the tripwire stays the detection authority.
  MergedConfidence? trackConfidence;

  /// Fix-to-fix consistency verdict for the current track (the honest
  /// NEES analogue for the covariance-free tracker). Null when there
  /// is no track.
  TrackConsistency? trackConsistency;

  /// Fix-to-fix consistency monitor (lane3 P8: RMSE alone can't catch
  /// an inconsistent tracker). Fed one fix per fused track update.
  final TrackConsistencyMonitor _consistencyMonitor =
      TrackConsistencyMonitor();

  /// Latest shadow (attenuation) grid for the tracking map.
  List<ShadowCell> shadow = [];

  /// Latest fused RTI disturbance image (rti_imaging_weights_spec):
  /// probability mass over the ground plane — "estimated disturbance
  /// location (ground projection)", never a located object.
  List<RtiCell> rtiImage = [];

  /// Nodes the tracker actually uses: the sim's canonical layout in
  /// simulated mode, the user's own layout in live mode.
  Map<String, NodePosition> get effectiveNodes =>
      (settings.simulatedMode && _simDriver != null)
          ? _simDriver!.nodeLayout
          : nodePositions;

  /// Link keys whose latest sample is currently disturbed
  /// (dip at/above threshold). Drives the DETECTED banner.
  List<String> get disturbedLinks {
    final out = <String>[];
    final now = DateTime.now();
    history.forEach((key, h) {
      if (h.isNotEmpty &&
          _isLive(h.last, now) &&
          h.last.isDisturbed(settings.dipThreshold)) {
        out.add(key);
      }
    });
    return out;
  }

  /// Undirected node pairs currently disturbed, as "idA|idB".
  /// Used to highlight links on the tracking map.
  Set<String> get disturbedPairs {
    final out = <String>{};
    final now = DateTime.now();
    history.forEach((_, h) {
      if (h.isNotEmpty &&
          _isLive(h.last, now) &&
          h.last.isDisturbed(settings.dipThreshold)) {
        final ids = [h.last.fromNode, h.last.toNode]..sort();
        out.add('${ids[0]}|${ids[1]}');
      }
    });
    return out;
  }

  /// All SDR band readings across live pollers (for the spectrum panel).
  List<SdrBand> get sdrBands {
    final out = <SdrBand>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is SdrDriver) out.addAll(d.latestBands);
    }
    return out;
  }

  /// True when at least one SDR driver is polling.
  bool get hasSdrDriver => _pollers.any((p) => p.driver is SdrDriver);

  /// The SDR drivers currently polling (usually one). The Spectrum
  /// tab reads ingest counters from these.
  List<SdrDriver> get sdrDrivers {
    final out = <SdrDriver>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is SdrDriver) out.add(d);
    }
    return out;
  }

  /// All wideband sweep steps across live SDR pollers, LOW to HIGH
  /// frequency (for the Spectrum tab). Display-only data: sweep
  /// steps never become LinkSamples, so they can never drive the
  /// tripwire, tracker, or merger.
  List<SweepStep> get sweepSteps {
    final out = <SweepStep>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is SdrDriver) out.addAll(d.latestSweepSteps);
    }
    out.sort((a, b) => a.centerMhz.compareTo(b.centerMhz));
    return out;
  }

  /// Strongest sweep peaks across live SDR pollers (top 20).
  List<SweepPeak> get sweepPeaks {
    final out = <SweepPeak>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is SdrDriver) out.addAll(d.latestSweepPeaks);
    }
    out.sort((a, b) => b.dbfs.compareTo(a.dbfs));
    return out.take(20).toList();
  }

  /// True when any SDR poller holds sweep steps from the current pass.
  bool get hasSweepSteps => sweepSteps.isNotEmpty;

  /// The Fetch (sensor ball) driver, when one is added and polling.
  /// Null when the operator has not added the FETCH driver — the
  /// Fetch view degrades to a setup hint, never to a confident
  /// "nothing is happening" (absence of a driver is not absence of
  /// a ball).
  FetchDriver? get fetchDriver {
    for (final p in _pollers) {
      final d = p.driver;
      if (d is FetchDriver) return d;
    }
    return null;
  }

  /// True when a Fetch driver is polling.
  bool get hasFetchDriver => fetchDriver != null;

  /// The SENSOR BUS driver, when one is added and polling. The LR20
  /// Fetch corroboration path runs through this driver, not through
  /// FetchDriver: it parses the same BINARY datagrams into
  /// SensorObservations that app_state's merger consults.
  GenericSensorDriver? get sensorBusDriver {
    for (final p in _pollers) {
      final d = p.driver;
      if (d is GenericSensorDriver) return d;
    }
    return null;
  }

  /// True when a SENSOR BUS driver is polling.
  bool get hasSensorBusDriver => sensorBusDriver != null;

  /// True when SENSOR BUS is configured AND enabled (whether or not
  /// polling is currently running). The Fetch view uses this to tell
  /// the operator the bus is missing before polling starts.
  bool get hasSensorBusConfig => radioConfigs
      .any((c) => c.driverId == 'sensor' && c.enabled);

  /// True when SENSOR BUS is configured at all, even disabled — the
  /// Fetch view's SENSOR BUS row uses this to distinguish
  /// "disabled" from "missing" (review fix).
  bool get hasSensorBusConfigured =>
      radioConfigs.any((c) => c.driverId == 'sensor');

  // ---- Fetch voice alerts (EXPERIMENTAL) ----
  // Spoken Fetch trip alerts through the EUD audio output into the
  // operator's hearing protection. Default OFF (fail-safe: nothing
  // speaks until the operator opts in). The Fetch driver itself
  // stays display-only — voice alerts read its events, they never
  // feed the tripwire, tracker, or merger.

  /// Persisted voice settings, SharedPreferences key
  /// 'rf_sentry_fetch_voice_v1' (own block, separate from the ZMeta
  /// settings block so a corrupt block can't take the other down).
  static const _fetchVoiceSettingsKey = 'rf_sentry_fetch_voice_v1';

  /// Voice alerts master switch. Default OFF.
  bool fetchVoiceEnabled = false;

  /// Local-notification trip alerts master switch (v0.30.0).
  /// Default OFF. Android only — the notifier is an explicit no-op
  /// elsewhere (see tripwire_notifications.dart), so the toggle is
  /// disabled off-Android in Settings.
  bool fetchNotificationsEnabled = false;

  /// Fast silence for the Fetch screen mute toggle. Default false.
  bool fetchVoiceMuted = false;

  /// TTS speech rate, 0.1–1.0. Default 0.5.
  double fetchVoiceRate = 0.5;

  /// Pure phrase + throttle logic (no audio). One instance for the
  /// app's lifetime so the per-sensor repeat window survives polls.
  final fetchVoiceAlerts = FetchVoiceAlerts();

  /// Operator pose (EUD GPS position; heading is null in v1 — see
  /// operator_pose.dart). Refreshed fire-and-forget from the poll
  /// loop, never blocking it.
  OperatorPoseProvider _operatorPose = OperatorPoseProvider();

  /// Throw point: operator position captured at the "Mark throw"
  /// tap. Session-only, never persisted. Null = no throw point.
  ThrowPoint? throwPoint;

  /// Short error from the last failed "Mark throw" (e.g. the
  /// GpsException message — already UI-ready). Null when the last
  /// capture succeeded or none was attempted.
  String? throwPointError;

  /// Voice service, created lazily on first use so an install that
  /// never enables voice alerts never touches the TTS platform
  /// channel. Disposed with the app.
  VoiceAlertService? _voiceService;

  /// Test hook: replace the voice service (and pose provider) with
  /// fakes so tests never touch flutter_tts or the location channel.
  @visibleForTesting
  set voiceAlertServiceForTest(VoiceAlertService s) => _voiceService = s;

  /// Notification sink, created lazily on first use so an install
  /// that never enables trip notifications never touches the
  /// notifications platform channel.
  TripwireNotifier? _tripwireNotifier;

  /// Test hook: replace the notifier with a fake so tests never
  /// touch flutter_local_notifications or the permission channel.
  @visibleForTesting
  set tripwireNotifierForTest(TripwireNotifier n) => _tripwireNotifier = n;

  TripwireNotifier get tripwireNotifier {
    final cur = _tripwireNotifier;
    if (cur != null) return cur;
    final next = LocalTripwireNotifier();
    _tripwireNotifier = next;
    return next;
  }

  @visibleForTesting
  set operatorPoseForTest(OperatorPoseProvider p) => _operatorPose = p;

  // --- Live GPS ("you are here", v0.28.0, EXPERIMENTAL) -----------

  OperatorPoseProvider? _liveGpsSubscribedPose;
  StreamSubscription<OperatorPosition>? _liveGpsFixSub;
  StreamSubscription<LiveGpsState>? _liveGpsStateSub;

  /// Current live-GPS stream state (off / starting / live /
  /// denied / unavailable). Denied or unavailable means the map
  /// falls back to the simulated operator position.
  LiveGpsState get liveGpsState => _operatorPose.liveState;

  /// Latest live-stream fix, or null when the stream never produced
  /// one (or was stopped). Freshness-guarded by the caller.
  OperatorPosition? get liveOperatorFix {
    final fix = _operatorPose.liveFix;
    if (fix == null) return null;
    return fix.freshAt(DateTime.now()) ? fix : null;
  }

  /// Follow mode: keep the Field map centered on the operator while
  /// on. Any map drag turns it off (the operator took over).
  bool liveGpsFollow = false;

  /// The position the Field map draws as "YOU": the live fix when
  /// one is fresh; otherwise the simulated operator position when in
  /// simulated mode (the demo anchor — the sim's operator stands
  /// there); otherwise null (no marker). Never a guessed position.
  OperatorPosition? get mapOperatorPosition {
    final live = liveOperatorFix;
    if (live != null) return live;
    if (settings.simulatedMode) {
      return OperatorPosition(
        lat: SimGroundFeed.demoOriginLat,
        lon: SimGroundFeed.demoOriginLon,
        at: DateTime.now(),
      );
    }
    return null;
  }

  /// True when the drawn marker comes from the live GPS stream
  /// (vs the simulated fallback).
  bool get mapOperatorIsLive => liveOperatorFix != null;

  /// Accuracy of the drawn marker, when it comes from live GPS.
  /// Null for the simulated marker (no ring is drawn for it).
  double? get mapOperatorAccuracyM =>
      mapOperatorIsLive ? liveOperatorFix!.accuracyM : null;

  /// Field meters of the map operator position, or null when it
  /// cannot be projected (no position, or no display origin).
  ({double x, double y})? get mapOperatorMeters {
    final pos = mapOperatorPosition;
    final origin = displayOrigin;
    if (pos == null || origin == null) return null;
    final m = latLonToMeters(pos.lat, pos.lon, origin.lat, origin.lon);
    return (x: m.x, y: m.y);
  }

  /// Distance in meters from the operator to the defended point,
  /// when both are known. The map status line uses it to say how
  /// far off the field the operator is (follow centers the map).
  double? get mapOperatorDistanceToDefendedM {
    final m = mapOperatorMeters;
    if (m == null) return null;
    final dx = m.x - defended.x;
    final dy = m.y - defended.y;
    return math.sqrt(dx * dx + dy * dy);
  }

  void _ensureLiveGpsSubscribed() {
    if (_liveGpsSubscribedPose == _operatorPose) return;
    unawaited(_liveGpsFixSub?.cancel());
    unawaited(_liveGpsStateSub?.cancel());
    _liveGpsSubscribedPose = _operatorPose;
    _liveGpsFixSub = _operatorPose.liveFixes.listen((_) => _onLiveGpsFix());
    _liveGpsStateSub =
        _operatorPose.liveStates.listen((_) => notifyListeners());
  }

  /// A live fix arrived. If the field has no origin yet, the first
  /// fix sets it (same rule as the GPS capture buttons: the first
  /// capture sets the origin), so the marker can project.
  void _onLiveGpsFix() {
    final fix = _operatorPose.liveFix;
    if (fix != null && gpsOrigin == null) {
      gpsOrigin = GpsOrigin(lat: fix.lat, lon: fix.lon);
      unawaited(_saveGpsOrigin());
      gpsMessage =
          'ORIGIN SET FROM YOUR POSITION — ${_accuracyNote(fix.accuracyM ?? 0)}';
    }
    notifyListeners();
  }

  /// Starts the live GPS stream. Safe to call in simulated mode
  /// (the web sim): the browser prompts for geolocation, and a
  /// denial leaves the simulated marker in place. Never throws —
  /// [liveGpsState] reports denied/unavailable instead.
  Future<void> startLiveGps() async {
    _ensureLiveGpsSubscribed();
    await _operatorPose.startLive();
    notifyListeners();
  }

  /// Stops the live GPS stream and clears follow mode. The marker
  /// falls back to the simulated position (simulated mode) or
  /// disappears (live mode, no position).
  Future<void> stopLiveGps() async {
    await _operatorPose.stopLive();
    liveGpsFollow = false;
    notifyListeners();
  }

  /// Follow on/off. Turning it on with no operator position is a
  /// no-op (nothing to follow).
  void setLiveGpsFollow(bool value) {
    if (value && mapOperatorPosition == null) return;
    liveGpsFollow = value;
    notifyListeners();
  }

  VoiceAlertService get voiceAlertService {
    final cur = _voiceService;
    if (cur != null) return cur;
    final next = VoiceAlertService(
      synthesizer: FlutterTtsVoiceSynthesizer(),
      speechRate: fetchVoiceRate,
    );
    _voiceService = next;
    return next;
  }

  Future<void> _loadFetchVoiceSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_fetchVoiceSettingsKey);
      if (raw == null) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final e = j['enabled'];
      if (e is bool) fetchVoiceEnabled = e;
      final n = j['notifications'];
      if (n is bool) fetchNotificationsEnabled = n;
      final m = j['muted'];
      if (m is bool) fetchVoiceMuted = m;
      final r = j['speechRate'];
      if (r is num) fetchVoiceRate = r.toDouble().clamp(0.1, 1.0);
    } catch (_) {
      // Corrupt prefs: keep defaults (voice stays OFF).
    }
    notifyListeners();
  }

  Future<void> _saveFetchVoiceSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _fetchVoiceSettingsKey,
        jsonEncode({
          'enabled': fetchVoiceEnabled,
          'notifications': fetchNotificationsEnabled,
          'muted': fetchVoiceMuted,
          'speechRate': fetchVoiceRate,
        }),
      );
    } catch (_) {}
  }

  /// Voice alerts on/off. Persists; takes effect on the next poll.
  Future<void> setFetchVoiceEnabled(bool v) async {
    fetchVoiceEnabled = v;
    await _saveFetchVoiceSettings();
    notifyListeners();
  }

  /// Trip notifications on/off. Persists. Enabling requests the
  /// notification permission in-app first (Android 13+
  /// POST_NOTIFICATIONS via permission_handler); when it is denied
  /// — or the platform posts no notifications at all (anything but
  /// Android in this build) — the requested state does NOT take
  /// effect and the previous value stands untouched (the
  /// permission is checked BEFORE mutating, so a denial never
  /// flips the stored value). Returns true when the requested
  /// state took effect. Turning off never touches permissions.
  Future<bool> setFetchNotificationsEnabled(bool v) async {
    if (v) {
      final granted = await tripwireNotifier.ensurePermission();
      if (!granted) {
        return false;
      }
    }
    fetchNotificationsEnabled = v;
    await _saveFetchVoiceSettings();
    notifyListeners();
    return true;
  }

  /// Fast silence (Fetch screen mute toggle). Persists.
  Future<void> setFetchVoiceMuted(bool v) async {
    fetchVoiceMuted = v;
    await _saveFetchVoiceSettings();
    notifyListeners();
  }

  /// Speech rate, clamped 0.1–1.0. Persists; applied to the live
  /// service when one exists.
  Future<void> setFetchVoiceRate(double r) async {
    fetchVoiceRate = r.clamp(0.1, 1.0);
    await _saveFetchVoiceSettings();
    unawaited(_voiceService?.setSpeechRate(fetchVoiceRate));
    notifyListeners();
  }

  /// Speak the fixed sample alert (Settings "Test voice"). No-op
  /// when voice alerts are off or muted — the button is disabled
  /// then too.
  void speakFetchVoiceTest() {
    if (!fetchVoiceEnabled || fetchVoiceMuted) return;
    voiceAlertService.speakTest();
  }

  /// Record the throw point from the operator's current position.
  /// On failure the old value is left untouched and
  /// [throwPointError] carries the short reason for the Fetch
  /// screen to show. Heading is null in v1 (compass deferred).
  Future<void> markThrowPoint() async {
    try {
      final pos = await _operatorPose.captureNow();
      throwPoint = ThrowPoint(
        lat: pos.lat,
        lon: pos.lon,
        at: pos.at,
        heading: _operatorPose.heading,
      );
      throwPointError = null;
    } catch (e) {
      throwPointError = '$e';
    }
    notifyListeners();
  }

  /// Forget the throw point (phrases fall back to live GPS, then to
  /// direction-free). Also clears any stale capture error.
  void clearThrowPoint() {
    throwPoint = null;
    throwPointError = null;
    notifyListeners();
  }

  /// Identities of Fetch events already considered for voice
  /// announcement (receivedAt + trip flags), oldest first, bounded.
  /// The driver store is newest-first and re-reports its events on
  /// every poll — without this, one trip would speak on every tick.
  final List<String> _announcedFetchEvents = [];

  static String _fetchEventKey(FetchEvent e) =>
      '${e.ballId}|${e.receivedAt.toIso8601String()}|'
      '${[for (final s in e.trippedSensors) s.name].join(',')}|'
      // A follow-up report at the same instant carrying MORE
      // distinct transmitters is a new scene (count rose), not a
      // duplicate — it must reach the voice estimate.
      '${e.bleTransmitters.length}/${e.wifiTransmitters.length}/'
      '${e.bleNewCount}/${e.wifiNewCount}/${e.bleNearby}/${e.wifiBeacons}';

  /// Test hook: drive the announce path directly (the real entry
  /// point is [_tickPoller], which needs a live poll loop).
  @visibleForTesting
  void announceFetchTripsForTest(FetchDriver driver) =>
      _maybeAnnounceFetchTrips(driver);

  /// Feed NEW Fetch trip events to the voice service and the trip
  /// notification sink. Called from [_tickPoller] after a
  /// successful Fetch poll — only when at least one alert channel
  /// is live (voice enabled and not muted, or trip notifications
  /// enabled), and not replaying. The two channels gate
  /// independently: a notification posts even when voice is off,
  /// and voice speaks even when notifications are off. The trigger
  /// is shared — one fresh, deduped trip producing a phrase from
  /// [FetchVoiceAlerts.nextPhrase] (which also throttles repeats
  /// per sensor) fires both channels beside each other; neither
  /// suppresses or replaces the other. Never throws into the poll
  /// loop and never blocks the tick: the pose refresh is
  /// fire-and-forget and speaking / posting are queued, not awaited.
  void _maybeAnnounceFetchTrips(FetchDriver driver) {
    final voiceOn = fetchVoiceEnabled && !fetchVoiceMuted;
    if ((!voiceOn && !fetchNotificationsEnabled) || replaying) return;
    try {
      unawaited(_operatorPose.refresh());
      final now = DateTime.now();
      final op = _operatorPose.currentPosition(now: now);
      for (final e in driver.events) {
        if (!e.anyTrip) continue;
        // Trust gate (review fix): LR20 LoRa reports are
        // unauthenticated by construction (e.untrusted) — a spoofed
        // packet must never speak or push. Bench-serial events are
        // trusted (untrusted false) and keep alerting.
        if (e.untrusted) continue;
        // Only fresh trips alert: an event that arrived while alerts
        // were off must not bark minutes later when one is switched on.
        if (now.difference(e.receivedAt) > const Duration(seconds: 30)) {
          continue;
        }
        final key = _fetchEventKey(e);
        if (_announcedFetchEvents.contains(key)) continue;
        _announcedFetchEvents.add(key);
        final phrase = fetchVoiceAlerts.nextPhrase(
          e,
          now: now,
          operatorPosition: op,
          heading: _operatorPose.heading,
          throwPoint: throwPoint,
          // Full stored history: the people-count estimate fuses
          // distinct transmitters across the window and reads its
          // count-delta baseline from before the trip.
          history: driver.events,
        );
        if (phrase != null) {
          if (voiceOn) voiceAlertService.enqueue(phrase);
          if (fetchNotificationsEnabled) {
            unawaited(tripwireNotifier.postTripAlert(
              title: 'Outride — Fetch trip',
              body: phrase,
            ));
          }
        }
      }
      while (_announcedFetchEvents.length > 200) {
        _announcedFetchEvents.removeAt(0);
      }
    } catch (e) {
      // Voice must never take down the poll loop.
      debugPrint('Fetch voice: announce failed: $e');
    }
  }

  /// ELRS Gemini signature evidence lines for the evidence view.
  ///
  /// Combines bridge-local signatures (wideband dual-frequency
  /// coincidence) with app-level cross-radio correlation (GemX:
  /// 2.4 GHz + 900 MHz chirps coinciding in time). Wording is the
  /// honesty contract: "Possible ELRS Gemini signature", never an
  /// identification.
  List<String> get elrsEvidenceLines {
    final now = DateTime.now();
    const cutoff = Duration(seconds: 120);
    final lines = <String>[];
    final chirps = <ElrsChirp>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! SdrDriver) continue;
      for (final s in d.latestSignatures) {
        if (now.difference(s.t) <= cutoff && s.score >= 0.3) {
          lines.add(s.displayLabel);
        }
      }
      chirps.addAll(d.recentChirps);
    }
    for (final s in GeminiCorrelator.correlate(chirps, now)) {
      if (s.score >= 0.3) lines.add(s.displayLabel);
    }
    return lines;
  }

  /// Gated ELRS corroboration contributions for the confidence merger.
  ///
  /// The signature is EXISTENCE evidence, not position evidence: it
  /// says "a LoRa-FHSS emitter with the Gemini dual-emission pattern
  /// is active", while the track's position comes from the RF
  /// tripwire. No geometry is claimed (and none is needed -- the
  /// contribution carries no position).
  ///
  /// Not double-counting: SDR band ENERGY already feeds the tripwire
  /// via virtual links; this is the modulation PATTERN on top of the
  /// energy -- a distinct measurement (chirp shape + dual-band time
  /// correlation), so it is independent evidence, not the same
  /// reading counted twice.
  List<GatedCorroboration> _elrsCorroborations(DateTime now) {
    final out = <GatedCorroboration>[];
    final healthy = _sdrSourceHealthy(now);
    if (!healthy) return out;
    const horizon = Duration(seconds: 60);
    void add(ElrsSignature s, String sensorId) {
      final age = now.difference(s.t);
      if (age.isNegative || age > horizon || s.score < 0.3) return;
      final w = reliabilityGate(
        alignmentQuality: s.score,
        age: age,
        stalenessHorizon: horizon,
        sourceHealthy: true,
      );
      if (w <= 0) return;
      out.add(GatedCorroboration(
        sensorId: sensorId,
        // Protocol-pattern evidence: comparable to a camera-motion
        // corroboration (0.15), scaled by the signature score through
        // the reliability gate. Never subtractive (merger enforces).
        boost: 0.15,
        gateWeight: w,
        note: s.displayLabel,
      ));
    }
    final chirps = <ElrsChirp>[];
    // Modes already contributed by a bridge-local signature: the app
    // correlator must not double-count the same emission (reviewer B).
    // Bridge-local modes are gemini-2g4/gemini-900m; app modes are
    // gemx/gemini-2g4, so only gemini-2g4 can collide.
    final bridgeModes = <String>{};
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! SdrDriver) continue;
      for (final s in d.latestSignatures) {
        bridgeModes.add(s.mode);
        add(s, 'elrs:${s.radio}:${s.mode}');
      }
      chirps.addAll(d.recentChirps);
    }
    for (final s in GeminiCorrelator.correlate(chirps, now)) {
      if (bridgeModes.contains(s.mode)) continue;
      add(s, 'elrs:app:${s.mode}');
    }
    return out;
  }

  /// Source health for the ELRS path: an SDR driver must be enabled
  /// and have polled recently -- otherwise the "no signature" silence
  /// is unmeasurable and the gate must read it as no information.
  bool _sdrSourceHealthy(DateTime now) {
    for (final p in _pollers) {
      if (p.driver is SdrDriver && p.config.enabled) {
        final lp = p.status.lastPoll;
        return lp != null &&
            now.difference(lp) < const Duration(seconds: 30);
      }
    }
    return false;
  }

  /// Per-positioned-node health from link freshness, for the tracking
  /// map's health overlay: ok = every touching link live, degraded =
  /// some stale, dead = links exist but all stale, unknown = no links
  /// touch this node yet.
  Map<String, NodeHealthStatus> get nodeHealthMap {
    final out = <String, NodeHealthStatus>{};
    final now = DateTime.now();
    for (final n in effectiveNodes.values) {
      final id = n.nodeId;
      var total = 0;
      var live = 0;
      history.forEach((key, samples) {
        if (samples.isEmpty) return;
        final parts = key.split(' → ');
        if (parts.length == 2 && (parts[0] == id || parts[1] == id)) {
          total++;
          if (_isLive(samples.last, now)) live++;
        }
      });
      out[id] = total == 0
          ? NodeHealthStatus.unknown
          : live == total
              ? NodeHealthStatus.ok
              : live > 0
                  ? NodeHealthStatus.degraded
                  : NodeHealthStatus.dead;
    }
    return out;
  }

  // ---- Camera confirmation (UPGRADE-ONLY) ----
  // Camera evidence may UPGRADE the displayed confidence of a detection —
  // it must NEVER veto or suppress one. A detection stands on RF evidence
  // alone; the camera can only add context. Absence of motion means
  // nothing (occlusion, night, facing away).
  // Camera settings key keeps the pre-rename name on purpose: renaming
  // it would orphan saved camera-confirmation settings on upgrade (same
  // reason the rf_sentry_*_v1 prefs keys are unchanged).
  static const _cameraSettingsKey = 'shepherd_camera_v1';

  CameraSettings cameraSettings = CameraSettings();
  late final CameraDriver _cameraDriver;

  bool get cameraConfirmationEnabled => cameraSettings.enabled;

  void _initCameraDriver() {
    _cameraDriver = CameraDriver(settings: cameraSettings);
    _cameraDriver.onObservation = (obs) {
      // Camera motion joins the shared observation store (bounded) and
      // the ZMeta export path (EO modality).
      sensorObservations.add(obs);
      if (sensorObservations.length > 500) {
        sensorObservations.removeRange(0, sensorObservations.length - 500);
      }
      unawaited(_emitZmetaSensorObs([obs]));
    };
    unawaited(_loadCameraSettings());
  }

  // ---- Universal sensor observations ----
  // Observations from GenericSensorDriver pollers (lidar, acoustic,
  // PIR, …) land here for the map overlay and evidence views. The RF
  // tripwire stays the detection authority; these are corroboration.
  final List<SensorObservation> sensorObservations = [];

  // ---- VOXL / Modal AI perception feed (voxl_integration_spec.md) ----
  // One entry per announced VOXL node, plus the bounded
  // latest-detections list the Drone tab panel reads. Live data
  // only — a node appears here when its bridge announces or sends
  // data, never from config or placeholder.
  final Map<String, VoxlNodeState> voxlNodes = {};

  /// Latest DETECT observations across VOXL nodes, newest first,
  /// bounded to the last [maxVoxlDetections].
  final List<SensorObservation> latestVoxlDetections = [];
  static const int maxVoxlDetections = 20;

  /// Max distinct VOXL nodes tracked in [voxlNodes] (same bound as
  /// GenericSensorDriver.maxSensors): a distinct-id announce storm
  /// must not grow memory without bound. Oldest-seen evicted first.
  static const int maxVoxlNodes = 200;

  /// Evict oldest-seen VOXL nodes past [maxVoxlNodes] (by
  /// lastSeenAt; never-seen first — defensive, nodes are only
  /// created with data).
  void _pruneVoxlNodes() {
    if (voxlNodes.length <= maxVoxlNodes) return;
    final sorted = voxlNodes.entries.toList()
      ..sort((a, b) {
        final ta = a.value.lastSeenAt;
        final tb = b.value.lastSeenAt;
        if (ta == null && tb == null) return 0;
        if (ta == null) return -1;
        if (tb == null) return 1;
        return ta.compareTo(tb);
      });
    for (final e in sorted.take(voxlNodes.length - maxVoxlNodes)) {
      voxlNodes.remove(e.key);
    }
  }

  /// Aggregate VOXL status for the Sensors grid card: Connected
  /// when any node is fresh, Standby when nodes exist but all are
  /// stale, Off when no node has ever announced.
  VoxlNodeStatus voxlStatusAt(DateTime now) {
    if (voxlNodes.isEmpty) return VoxlNodeStatus.off;
    for (final n in voxlNodes.values) {
      if (n.statusAt(now) == VoxlNodeStatus.connected) {
        return VoxlNodeStatus.connected;
      }
    }
    return VoxlNodeStatus.standby;
  }

  /// Friendly-airframe classification (Skydio P1): folds CoT
  /// platform observations, Remote ID contacts and mesh-node
  /// evidence into capability-class records. Display and
  /// correlation-priority only — records never feed detection, the
  /// tracker, or the confidence merger, and a registry match never
  /// suppresses anything.
  final AirframeClassifier airframes = AirframeClassifier();

  /// Remote ID receiver (Skydio P2). Receive-only; rides the BLE
  /// scan via its advertisement hook plus the Android Wi-Fi survey.
  final RemoteIdService remoteId = RemoteIdService();

  // ---- v0.26.0 Fieldwatch-borrow integration (additive, opt-in) --
  // Nothing here touches detection, the tracker, the merger, the
  // gateway, CoT, or ZMeta: these are identification / proximity /
  // display layers only, and every one degrades to off when its
  // input is missing.

  /// Merged device-signature catalog: built-in entries plus any
  /// user-added entries from device_signatures.json. Starts
  /// built-in only; [loadUserSignatures] refreshes it from disk.
  /// Matches are HYPOTHESES, never identity (see
  /// device_signatures.dart). The catalog loads regardless of the
  /// [AppSettings.deviceSignaturesEnabled] switch; screens gate
  /// DISPLAY on that switch.
  DeviceSignatureCatalog deviceSignatures =
      const DeviceSignatureCatalog();

  /// User-signature load problems, surfaced in Settings (never
  /// silent, never a crash). Empty means the user file was absent,
  /// empty, or fully valid.
  List<String> get deviceSignatureWarnings =>
      deviceSignatures.userLoadWarnings;

  /// Loads user-added signatures from `device_signatures.json` in
  /// the app documents directory and merges them over the built-in
  /// catalog via [DeviceSignatureCatalog.fromUserJsonText]. A
  /// missing file means built-in only (no warning — absence is the
  /// normal state). A malformed file degrades to built-in only
  /// with a surfaced warning. Never throws.
  Future<void> loadUserSignatures() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/device_signatures.json');
      if (!await file.exists()) {
        if (deviceSignatures.userSignatures.isNotEmpty ||
            deviceSignatures.userLoadWarnings.isNotEmpty) {
          deviceSignatures = const DeviceSignatureCatalog();
          if (!_disposed) notifyListeners();
        }
        return;
      }
      final text = await file.readAsString();
      deviceSignatures =
          DeviceSignatureCatalog.fromUserJsonText(text);
    } catch (e) {
      // Unreadable file degrades to built-in only with a reason,
      // never to a crash and never to silently dropped entries.
      deviceSignatures = DeviceSignatureCatalog(userLoadWarnings: [
        'User signatures ignored: could not read '
            'device_signatures.json ($e) — built-in catalog only.',
      ]);
    }
    if (!_disposed) notifyListeners();
  }

  /// Phone-only tier, evaluated LIVE from actual driver state —
  /// not from a stored flag. The tier is active only when the
  /// [AppSettings.phoneTierEnabled] switch is on AND no mesh/SDR
  /// hardware is attached:
  /// - mesh: a Silvus/MPU5/L3Harris/Meshtastic/sim poller, or
  ///   simulated mode itself (the sim mesh is the active picture,
  ///   so the phone banner never flickers over it before Start);
  /// - SDR: an SDR-bridge or KrakenDF poller ([hasSdrDriver] plus
  ///   the Kraken driver id);
  /// - serial-class: an ESP32-node poller.
  /// start()/stop() already notifyListeners, so this recomputes on
  /// every attachment change. Sensor-bus and camera pollers are
  /// corroboration feeds, not mesh/SDR coverage, so they neither
  /// activate nor deactivate the tier: the tier's claim is only
  /// ever "no mesh/SDR hardware attached", and its banner lists
  /// phone sources only. When the switch is off, the tier
  /// evaluates as inactive by construction (a synthetic
  /// attached-mesh state).
  PhoneTier get phoneTier {
    if (!settings.phoneTierEnabled) {
      return PhoneTier.evaluate(
        hardware: const HardwareAttachment(meshDriverAttached: true),
      );
    }
    const meshIds = {'silvus', 'mpu5', 'harris', 'meshtastic', 'sim'};
    final pollerIds = {
      for (final p in _pollers) p.config.driverId,
    };
    // v0.26.0 fix-pass: (1) a mesh driver CONFIGURED in the saved
    // radio list deactivates the tier even when it is not polling
    // — a mesh user who has not pressed START (or pressed STOP)
    // must not see a false PHONE-ONLY banner; (2) until the saved
    // list has finished loading, no attachment determination has
    // been made at all, so the tier stays inactive rather than
    // guessing phone-only. Simulated mode still counts as
    // mesh-attached. (3) Source availability is passed for real:
    // Remote ID and the signature library are available only when
    // their switches are actually on, so the banner can never
    // claim all five sources while one is switched off.
    final configuredMesh = !_radiosLoaded ||
        radioConfigs.any((c) => meshIds.contains(c.driverId));
    return PhoneTier.evaluate(
      hardware: HardwareAttachment(
        meshDriverAttached:
            settings.simulatedMode ||
                pollerIds.any(meshIds.contains),
        sdrAttached:
            hasSdrDriver || pollerIds.contains('kraken'),
        serialDriverAttached: pollerIds.contains('esp32'),
        meshDriverConfigured: configuredMesh,
      ),
      sourceAvailable: {
        PhoneScanSource.remoteId: remoteId.enabled,
        PhoneScanSource.signatureLibrary:
            settings.deviceSignaturesEnabled,
      },
    );
  }

  /// Last motion-sensor error from the current Hunt session's step
  /// source, if any — surfaced on the Hunt screen (v0.26.0
  /// fix-pass; previously written and read by nothing). Null when
  /// no session is running or the sensor has not errored.
  String? get huntSensorError {
    final source = _huntStepSource;
    return source is SensorsPlusStepSource ? source.lastError : null;
  }

  /// Shared bounded (50 MB LRU) tile cache for the offline-maps
  /// pattern. Cache-first; missing tiles degrade to the honestly
  /// labeled blank grid, never an invented map.
  /// True 1:1 tile scale preference, shared by both maps.
  bool _tileOneToOne = true;
  bool get tileOneToOne => _tileOneToOne;
  void setTileOneToOne(bool value) {
    if (_tileOneToOne == value) return;
    _tileOneToOne = value;
    notifyListeners();
  }

  // ---- ArcGIS location services (key-gated, secure storage) ----
  // Elevation / unstored geocoding / routing, wired Dec 15 2026
  // into Settings + chat commands. No key = no Esri request.
  // Geocode results are display-only: returned as text, never
  // persisted (temporary-privilege terms).

  /// Test seam: fake ArcGIS client (MockClient). Production null.
  ArcGisServices? arcGisServicesOverride;

  bool get arcGisEnabled => settings.arcgisApiKey.trim().isNotEmpty;

  ArcGisServices? _arcGisCache;
  String _arcGisCacheKey = '';
  ArcGisServices get _arcGis {
    if (arcGisServicesOverride != null) return arcGisServicesOverride!;
    final key = settings.arcgisApiKey.trim();
    if (_arcGisCache == null || _arcGisCacheKey != key) {
      _arcGisCache = ArcGisServices(apiKey: key);
      _arcGisCacheKey = key;
    }
    return _arcGisCache!;
  }

  static const _arcGisOff =
      'ArcGIS is off — no API key saved. Add one in Settings '
      '(secure storage) to use elevation, geocoding, and '
      'routing. No request was sent.';

  /// Defended point as WGS84, or null without a GPS origin.
  ({double lat, double lon})? get defendedLatLon {
    final o = gpsOrigin;
    if (o == null) return null;
    return GeoProjection(originLat: o.lat, originLon: o.lon)
        .metersToLatLon(defended.x, defended.y);
  }

  static String _fmtLatLon(double lat, double lon) =>
      '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}';

  /// Elevation at the defended point (GPS origin required).
  Future<String> arcGisElevationHere() async {
    if (!arcGisEnabled && arcGisServicesOverride == null) {
      return _arcGisOff;
    }
    final at = defendedLatLon;
    if (at == null) {
      return 'No GPS origin set yet — set the origin first, '
          'then I can read elevation at the defended point.';
    }
    final r = await _arcGis.elevationAtDetailed(at.lat, at.lon);
    if (!r.ok) return r.operatorMessage;
    final m = r.value!;
    return 'Elevation at the defended point '
        '(${_fmtLatLon(at.lat, at.lon)}): ${m.toStringAsFixed(1)} m '
        '(${(m * 3.28084).toStringAsFixed(0)} ft) above mean sea '
        'level. Powered by Esri.';
  }

  /// Unstored geocode, display-only.
  Future<String> arcGisGeocode(String place) async {
    final r = await _arcGis.geocodeDetailed(place);
    if (!r.ok) return r.operatorMessage;
    final v = r.value!;
    return '${v.label}: ${_fmtLatLon(v.lat, v.lon)} '
        '(ArcGIS, display only — not stored).';
  }

  /// Road route from the defended point to a named place
  /// (geocoded unstored, then routed; nothing persisted).
  Future<String> arcGisRouteTo(String place) async {
    if (!arcGisEnabled && arcGisServicesOverride == null) {
      return _arcGisOff;
    }
    final from = defendedLatLon;
    if (from == null) {
      return 'No GPS origin set yet — set the origin first, '
          'then I can route from the defended point.';
    }
    final g = await _arcGis.geocodeDetailed(place);
    if (!g.ok) return g.operatorMessage;
    final dest = g.value!;
    final r = await _arcGis.routeDetailed(
        from.lat, from.lon, dest.lat, dest.lon);
    if (!r.ok) return r.operatorMessage;
    final v = r.value!;
    final mins = v.minutes.round();
    final time = mins >= 60
        ? '${mins ~/ 60} h ${mins % 60} min'
        : '$mins min';
    return 'Route to ${dest.label}: ${v.km.toStringAsFixed(1)} km '
        '(${(v.km * 0.621371).toStringAsFixed(1)} mi), about $time '
        'by road. Powered by Esri.';
  }


  /// Worldwide place search for the offline-pack picker
  /// (countries / subdivisions / cities). Explicit operator
  /// search only; unstored geocode, display-only candidates.
  Future<ArcGisResult<List<ArcGisPlace>>> arcGisSearchPlaces(
      String query) async {
    if (!arcGisEnabled && arcGisServicesOverride == null) {
      return const ArcGisResult(ArcGisStatus.noKey);
    }
    return _arcGis.searchPlacesDetailed(query);
  }

  /// Online ArcGIS road-route summary between two points.
  /// Offline straight-line planning lives in offline_route.dart
  /// and needs no key or network.
  Future<ArcGisResult<({double km, double minutes})>> arcGisRoadRoute(
      double fromLat, double fromLon, double toLat, double toLon) async {
    if (!arcGisEnabled && arcGisServicesOverride == null) {
      return const ArcGisResult(ArcGisStatus.noKey);
    }
    return _arcGis.routeDetailed(fromLat, fromLon, toLat, toLon);
  }

  /// Current Hunt session, if one is running. Created by
  /// [startHuntSession], ended by [endHuntSession]. The session
  /// itself is proximity-only: its loudest cell is never a
  /// position fix.
  HuntTracker? huntSession;

  /// Step source owned by the current Hunt session (kept beside
  /// the tracker because [HuntTracker.dispose] only cancels its
  /// step subscription — the sensor subscription itself is closed
  /// here in [endHuntSession]).
  StepSource? _huntStepSource;

  /// Starts a Hunt session (disposing any previous one first) and
  /// starts its motion-sensor step source. Callbacks are the
  /// screen's to wire: onBeep → system click + flash, onVibrate →
  /// haptics. There is no audio plugin in this build, so the beep
  /// is a system click, not a dedicated tone — documented in the
  /// Hunt screen header.
  HuntTracker startHuntSession({
    void Function(HuntFeedback feedback)? onBeep,
    void Function(HuntFeedback feedback)? onVibrate,
    void Function(HuntFeedback feedback)? onFeedback,
  }) {
    final previous = huntSession;
    huntSession = null;
    unawaited(previous?.dispose());
    unawaited(_huntStepSource?.dispose());
    final stepSource = SensorsPlusStepSource();
    _huntStepSource = stepSource;
    stepSource.start();
    final session = HuntTracker(
      stepSource: stepSource,
      onBeep: onBeep,
      onVibrate: onVibrate,
      onFeedback: onFeedback,
    );
    huntSession = session;
    notifyListeners();
    return session;
  }

  /// Ends the current Hunt session and closes its step source.
  /// Safe to call with no session running.
  Future<void> endHuntSession() async {
    final session = huntSession;
    huntSession = null;
    final stepSource = _huntStepSource;
    _huntStepSource = null;
    await session?.dispose();
    await stepSource?.dispose();
    if (!_disposed) notifyListeners();
  }

  /// Last field-local position per mesh node id — Class A motion
  /// evidence (a registry-matched node whose position moves in 3D).
  final Map<String, ({double x, double y, double h})> _nodePosTrail = {};
  DateTime _lastSensorPull = DateTime.fromMillisecondsSinceEpoch(0);

  void _collectSensorObservations(_DriverPoller p) {
    final d = p.driver;
    if (d is! GenericSensorDriver) return;
    _collectFromSensorDriver(d);
  }

  /// Test seam: run the sensor-driver collection path directly
  /// (driver → [voxlNodes] / [sensorObservations] /
  /// [latestVoxlDetections]) without a poller timer.
  @visibleForTesting
  void collectSensorObservationsForTest(GenericSensorDriver d) =>
      _collectFromSensorDriver(d);

  /// Test seam: run the track-confidence merger directly (see
  /// [_mergeTrackConfidence]) without a live tracker tick.
  @visibleForTesting
  MergedConfidence mergeTrackConfidenceForTest(
          DateTime now, TrackEstimate t) =>
      _mergeTrackConfidence(now, t);

  /// Test seam: mark the attached sensor-bus poller as polled at
  /// [now] (mirrors what a real poll tick records in
  /// DriverStatus.lastPoll) so the merger's source-health gate
  /// passes in tests without a polling timer.
  @visibleForTesting
  void markSensorPollForTest(DateTime now) {
    for (final p in _pollers) {
      if (p.driver.driverId == 'sensor') p.status.lastPoll = now;
    }
  }

  void _collectFromSensorDriver(GenericSensorDriver d) {
    // VOXL node state rides the same poller channel (no second
    // channel): announce/pose/status snapshots every tick, DETECTs
    // via the observation store below.
    _collectVoxlState(d);
    final fresh = d.observationsSince(_lastSensorPull);
    if (fresh.isEmpty) return;
    _lastSensorPull = DateTime.now();
    sensorObservations.addAll(fresh);
    // Experimental: camera motion events are B18 confirm-tier
    // context for the bench recording (events only — no boxes
    // exist in the app).
    if (benchRecorder.isRecording) {
      for (final o in fresh) {
        if (o.type == SensorObsType.motion) {
          benchRecorder.recordCamera(o);
        }
      }
    }
    if (sensorObservations.length > 500) {
      sensorObservations.removeRange(0, sensorObservations.length - 500);
    }
    for (final o in fresh) {
      if (o.type != SensorObsType.detect) continue;
      final node = voxlNodes.putIfAbsent(
          o.sensorId, () => VoxlNodeState(sensorId: o.sensorId));
      node.lastDetectAt = o.timestamp;
      node.detectionCount++;
      latestVoxlDetections.insert(0, o);
    }
    if (latestVoxlDetections.length > maxVoxlDetections) {
      latestVoxlDetections.removeRange(
          maxVoxlDetections, latestVoxlDetections.length);
    }
    // DETECTs register nodes too — bound the map here as well.
    _pruneVoxlNodes();
    unawaited(_emitZmetaSensorObs(fresh));
    // v0.28.0 Fleet: a sensing node shares its sensor-bus
    // observations with joined peers (encrypted, per-pair session
    // keys). shareObservation is a no-op when unjoined, when this
    // EUD has no live Silvus radio, or when no peer session exists.
    unawaited(fleetService.shareObservations(fresh));
  }

  /// Merge the driver's VOXL announce/pose/status snapshots into
  /// [voxlNodes]. Newest wins per node; nodes are never removed
  /// here for going quiet — a node that stops announcing reads
  /// Standby, and Off means never announced. The map itself is
  /// bounded ([maxVoxlNodes], oldest-seen evicted) so a
  /// distinct-id announce storm cannot grow memory without bound.
  void _collectVoxlState(GenericSensorDriver d) {
    for (final a in d.latestVoxlAnnounces().values) {
      final node = voxlNodes.putIfAbsent(
          a.sensorId, () => VoxlNodeState(sensorId: a.sensorId));
      final prev = node.lastAnnounce;
      if (prev == null || !a.timestamp.isBefore(prev.timestamp)) {
        node.lastAnnounce = a;
      }
    }
    for (final p in d.latestVoxlPose().values) {
      final node = voxlNodes.putIfAbsent(
          p.sensorId, () => VoxlNodeState(sensorId: p.sensorId));
      final prev = node.latestPose;
      if (prev == null || !p.timestamp.isBefore(prev.timestamp)) {
        node.latestPose = p;
      }
    }
    for (final s in d.latestVoxlStatus().values) {
      final node = voxlNodes.putIfAbsent(
          s.sensorId, () => VoxlNodeState(sensorId: s.sensorId));
      final prev = node.latestStatus;
      if (prev == null || !s.timestamp.isBefore(prev.timestamp)) {
        node.latestStatus = s;
      }
    }
    _pruneVoxlNodes();
  }

  /// Emits acoustic/EO sensor observations to the ZMeta gateway.
  /// Same fail-closed gate as detections: never during replay, never
  /// to a non-local host unless the link is secured. RANGE/BINARY/
  /// ENERGY have no honest ZMeta modality and stay local.
  Future<void> _emitZmetaSensorObs(List<SensorObservation> obs) async {
    if (replaying) return;
    if (!settings.zmetaEnabled) return;
    if (!_zmetaEmitAllowed()) return;
    try {
      final send = _zmetaSendFn();
      final platform = settings.zmetaPlatformId.trim().isEmpty
          ? 'outride-mesh-1'
          : settings.zmetaPlatformId.trim();
      for (final o in obs) {
        // Trust gate (review fix): an untrusted observation is never
        // exported to ZMeta — a spoofed LoRa report must not leave
        // the device dressed as sensor evidence. Trusted MOTION
        // still exports; RANGE/BINARY/ENERGY/DETECT stay local via
        // toZMetaPayload returning null.
        if (o.untrusted) continue;
        final evt = zmetaSensorObservation(platformId: platform, obs: o);
        if (evt == null) continue; // no honest modality — stays local
        await send(evt);
      }
    } catch (_) {}
  }

  Future<void> _loadCameraSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cameraSettingsKey);
      if (raw == null) return;
      cameraSettings = CameraSettings.fromJson(
          jsonDecode(raw) as Map<String, dynamic>);
      _cameraDriver.settings
        ..enabled = cameraSettings.enabled
        ..webhookPort = cameraSettings.webhookPort
        ..onvifAddress = cameraSettings.onvifAddress
        ..onvifUser = cameraSettings.onvifUser
        ..onvifPass = cameraSettings.onvifPass
        ..snapshotUrlTemplate = cameraSettings.snapshotUrlTemplate;
      if (cameraSettings.enabled) unawaited(_cameraDriver.start());
      notifyListeners();
    } catch (_) {}
  }

  Future<void> saveCameraSettings(CameraSettings s) async {
    cameraSettings = s;
    _cameraDriver.settings
      ..enabled = s.enabled
      ..webhookPort = s.webhookPort
      ..onvifAddress = s.onvifAddress
      ..onvifUser = s.onvifUser
      ..onvifPass = s.onvifPass
      ..snapshotUrlTemplate = s.snapshotUrlTemplate;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cameraSettingsKey, jsonEncode(s.toJson()));
    } catch (_) {}
    if (s.enabled) {
      unawaited(_cameraDriver.start());
    } else {
      _cameraDriver.dispose();
    }
    notifyListeners();
  }

  void toggleCameraConfirmation(bool on) {
    cameraSettings.enabled = on;
    unawaited(saveCameraSettings(cameraSettings));
  }

  /// Upgrade-only camera confirmation request. Consults recent camera
  /// motion: CORROBORATED upgrades displayed confidence; anything else
  /// leaves the RF detection standing unchanged.
  CameraConfirmationResult requestCameraConfirmation(CrossingEvent e) {
    if (!cameraSettings.enabled) {
      return const CameraConfirmationResult(
        'NOT_CONFIGURED',
        'No camera integration configured. '
        'Detection stands on RF evidence alone.',
      );
    }
    final motion = _cameraDriver.recentMotion(const Duration(seconds: 30));
    if (motion.isNotEmpty) {
      return CameraConfirmationResult(
        'CORROBORATED',
        '${motion.length} camera motion observation(s) within 30 s of '
        'the detection window. Displayed confidence upgraded; RF '
        'evidence unchanged.',
      );
    }
    return const CameraConfirmationResult(
      'NO_MOTION',
      'Camera configured but no motion in the detection window. '
      'Informational only — detection stands on RF evidence alone.',
    );
  }

  /// Deterministic-engine single-field apply: mutate + persist
  /// + reconfigure feeds WITHOUT wiping session/history/events
  /// (applySettings is the Settings-screen save and clears).
  void applySettingField(String camelKey, Object value) {
    if (camelKey == 'radioIp') {
      settings.radioIp = value as String;
    } else if (camelKey == 'subnet') {
      settings.subnet = value as String;
    } else if (camelKey == 'sdrStationLat') {
      settings.sdrStationLat = (value as num).toDouble();
    } else if (camelKey == 'sdrStationLon') {
      settings.sdrStationLon = (value as num).toDouble();
    } else if (camelKey == 'sdrEnbLat') {
      settings.sdrEnbLat = (value as num).toDouble();
    } else if (camelKey == 'sdrEnbLon') {
      settings.sdrEnbLon = (value as num).toDouble();
    } else if (camelKey == 'sdrEnbCenterMhz') {
      settings.sdrEnbCenterMhz = (value as num).toDouble();
    } else {
      settings.applyJson({camelKey: value});
    }
    settings.mayaraHost = MayaraFeed.sanitizeHost(settings.mayaraHost);
    unawaited(_saveSettings());
    NodeUdpHub.setAllowedSourcesFromText(settings.trustedSources);
    _configureZmetaTimers();
    unawaited(_configureCot());
    unawaited(_configureCooperativeFeeds());
    unawaited(_configureAdos());
    _configureMayara();
    applySdrStationFromSettings();
    notifyListeners();
  }

  void applySettings(AppSettings s) {
    final wasPolling = polling;
    final wasWifi = wifiVisionEnabled;
    stop();
    // v0.29.7: the PUBLIC web sim always runs simulated — a save from
    // any UI path (including the Settings screen) must never unlock it.
    // Force the incoming value before assignment so the persisted save
    // agrees too. The experimental web build is exempt (live-feed
    // client; simulated is an explicit toggle there).
    if (_isWeb && !kIsExperimentalBuild) s.simulatedMode = true;
    // The Settings screen saves the raw field text through
    // here: sanitize on this real save path too, so a pasted
    // Mayara URL never persists as the address.
    s.mayaraHost = MayaraFeed.sanitizeHost(s.mayaraHost);
    // ArcGIS key: blank field = keep stored key; typed = replace.
    if (s.arcgisApiKey.trim().isEmpty) {
      s.arcgisApiKey = settings.arcgisApiKey;
    } else {
      unawaited(ArcGisKeyStore.save(s.arcgisApiKey));
    }
    settings = s;
    // v0.29.3: a settings save can change the tile source — keep
    // the web loader on the selected USGS source.
    unawaited(_saveSettings());
    NodeUdpHub.setAllowedSourcesFromText(s.trustedSources);
    // A settings save is also how a completed (re-)join lands: drop
    // the ingest emitter's cached token so the freshly stored token
    // takes effect on the next send, not after the cache TTL.
    _zmetaHttps?.invalidateToken();
    _applySkydioSettings();
    _configureZmetaTimers();
    unawaited(_configureCot());
    unawaited(_configureCooperativeFeeds());
    unawaited(_configureAdos());
    _configureMayara();
    // Via _newTripwire() so the ARTI layer is re-attached (a bare
    // Tripwire() silently lost it until the next full start).
    _tripwire = _newTripwire();
    _tracker.reset();
    _clearTrackState();
    history.clear();
    events.clear();
    triage.clear();
    error = null;
    connectionLabel = 'Idle — press Start';
    if (wasWifi) {
      wifi.stop();
      wifi.dipThresholdDb = settings.wifiDipThresholdDb;
      wifi.start(simulate: settings.simulatedMode);
    }
    // Re-arm the Doppler geometry against the new settings right away
    // (start() also does this when polling resumes). In AUTO station
    // mode this is what kicks the first GPS fix.
    applySdrStationFromSettings();
    // v0.26.0: a settings save refreshes the user-signature catalog
    // so warnings in Settings stay current after the operator edits
    // device_signatures.json (or toggles the library on).
    unawaited(loadUserSignatures());
    // A settings save can flip the auto-connect switch (or live/sim)
    // while idle: apply it now, not only on the next Start (B1).
    _applyWatcherSwitch();
    notifyListeners();
    if (wasPolling) start();
  }

  void start() {
    _operatorStopped = false;
    stop();
    if (!settings.simulatedMode && !_radiosLoaded) {
      _startPending = true;
      connectionLabel = 'Loading saved radios…';
      notifyListeners();
      _radiosReady.then((_) {
        if (_startPending && !_disposed) {
          _startPending = false;
          start();
        }
      });
      return;
    }
    // START always begins a fresh session: new baselines, new link set.
    // (Establish the baseline with the area clear: whatever is standing
    // in a link when its baseline is learned is invisible until it moves.)
    _tracker.reset();
    _clearTrackState();
    history.clear();
    _tripwire = _newTripwire();
    _latestByPoller.clear();
    _lastSampleTs.clear();
    _lastFuse = null;
    _startedAt = DateTime.now();
    _lastCoverage = null;
    _lastAlertAt.clear();
    polling = true;
    error = null;
    unawaited(_maybeStartFeedServer());
    if (settings.simulatedMode) {
      _simDriver = SimulatedDriver(pollInterval: settings.pollInterval);
      _addPoller(
        RadioConfig(
          driverId: 'sim',
          address: '',
          label: 'SIMULATED MESH',
          pollInterval: settings.pollInterval,
        ),
        _simDriver!,
      );
      connectionLabel = 'Starting simulation…';
    } else {
      if (radioConfigs.isEmpty) {
        // First run after the multi-driver upgrade: migrate the legacy
        // single-radio setting.
        radioConfigs.add(RadioConfig(
          driverId: 'silvus',
          address: settings.radioIp,
          pollInterval: settings.pollInterval,
        ));
        _saveRadios();
      }
      for (final c in radioConfigs.where((c) => c.enabled)) {
        try {
          final d = driverFor(c);
          if (d.isImplemented) _addPoller(c, d);
        } catch (_) {
          // Unknown driver id: skip it rather than killing the loop.
        }
      }
      connectionLabel = _pollers.isEmpty
          ? 'No radios enabled — add one in Settings'
          : 'Connecting…';
    }
    // Re-arm the persisted Doppler geometry on the fresh drivers.
    applySdrStationFromSettings();
    notifyListeners();
    for (final p in _pollers) {
      _tickPoller(p);
      p.timer = Timer.periodic(
        Duration(milliseconds: (p.config.pollInterval * 1000).round()),
        (_) => _tickPoller(p),
      );
    }
    // Dead-man check: runs even if every poll hangs, so the banner can't
    // freeze on its last (possibly CLEAR) state.
    _watchdog = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _watchdogTick(),
    );
    // Device auto-connect: plugged-in radios validate themselves in.
    // Idempotent — stop() tore the old coordinator down on re-entry.
    _startAutoConnect();
  }

  DateTime? _cotListenRetryAt;

  /// A listener whose bind failed or whose socket died is retried
  /// every 15 s instead of staying dead until the next settings edit.
  /// Routed through _configureCot (not l.start() directly) so the retry
  /// always operates on the current listener under the generation guards —
  /// a bare l.start() could resurrect a discarded listener and leak an
  /// orphan multicast socket.
  void _retryCotListener() {
    final l = _cotListener;
    if ((!settings.cotListenEnabled &&
            !settings.aryaosEnabled &&
            !settings.sparrowEnabled) ||
        l == null) {
      return;
    }
    if (l.isListening || l.lastError == null) return;
    final now = DateTime.now();
    final last = _cotListenRetryAt;
    if (last != null && now.difference(last) < const Duration(seconds: 15)) {
      return;
    }
    _cotListenRetryAt = now;
    unawaited(_configureCot());
  }

  void _watchdogTick() {
    _retryCotListener();
    _foldAirframeEvidence();
    if (!polling) return;
    final level = health.level;
    final prev = _lastCoverage;
    _lastCoverage = level;
    if ((level == Coverage.blind || level == Coverage.degraded) &&
        level != prev) {
      unawaited(_alert(AlertKind.fault));
    }
    // Home list stays live while polling: poller last-poll/error
    // freshness drives each config row's status (syncConfigs only
    // notifies when a row actually changes).
    _syncHomeConfigs();
    notifyListeners();
  }

  /// Beep + buzz. Rate-limited per kind so a flapping link can't turn the
  /// device into a siren. Uses only Flutter's built-in platform sound and
  /// haptics; on a platform without them this is a silent no-op.
  Future<void> _alert(AlertKind kind) async {
    if (!alertsEnabled) return;
    final now = DateTime.now();
    final last = _lastAlertAt[kind];
    if (last != null && now.difference(last) < const Duration(seconds: 5)) {
      return;
    }
    _lastAlertAt[kind] = now;
    try {
      final pulses = kind == AlertKind.detection ? 3 : 2;
      for (var i = 0; i < pulses; i++) {
        await SystemSound.play(SystemSoundType.alert);
        await HapticFeedback.heavyImpact();
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } catch (_) {}
  }

  void _addPoller(RadioConfig config, RadioDriver driver) {
    _pollers.add(_DriverPoller(config: config, driver: driver));
  }

  /// Test seam: attach a driver directly (bypasses radio persistence
  /// and polling) so monitor-section getters can be tested.
  @visibleForTesting
  void attachDriverForTest(RadioDriver driver) {
    _addPoller(
      RadioConfig(
        driverId: driver.driverId,
        address: 'test',
        label: 'TEST',
        pollInterval: 1.0,
      ),
      driver,
    );
  }

  /// The session recorder. Toggle from Settings; records raw samples.
  final RecordingService recorder = RecordingService();

  bool get isRecording => recorder.isRecording;

  /// True while a recording is being replayed instead of live radios.
  bool replaying = false;

  Future<String> startRecording() async {
    final path = await recorder.start();
    notifyListeners();
    return path;
  }

  Future<String> stopRecording() async {
    final summary = await recorder.stop();
    notifyListeners();
    return summary;
  }

  /// EXPERIMENTAL — bench recording (bench_record.dart). Records
  /// real field sessions the benches can run on: dip_db from a
  /// vacant-baseline window + operator-declared scripted truth, in
  /// the BenchSession format the B1 harness reads. Never touches
  /// live detection, alerting, tripwire, or fleet paths — it only
  /// observes the sample stream the live pipeline already sees.
  final BenchRecorder benchRecorder = BenchRecorder();

  /// EXPERIMENTAL — the feed server this node serves the live web
  /// build from (feed_server.dart), and the feed client this build
  /// uses when it is itself a web client (feed_client.dart). The
  /// mesh is untouched: the server lives ON one mesh node; the web
  /// app connects to it as a client and never joins the mesh.
  final FeedServer feedServer = FeedServer();
  final FeedClient feedClient = FeedClient();

  /// Last feed-server start result (address label or `ERROR: ...`).
  String feedServerStatus = 'off';

  /// CSI/sweep rows already fed to the bench recorder this session
  /// (dedupe keys — the live-CSI and sweep accessors return the
  /// current window, not just fresh rows).
  final Set<String> _seenCsi = {};
  final Set<String> _seenSweep = {};

  /// Start a bench recording. Returns the session file path, or an
  /// `ERROR: ...` string on failure (never throws).
  Future<String> startBenchRecording(BenchRecordConfig config) async {
    final dir = await getApplicationDocumentsDirectory();
    final path =
        await benchRecorder.start(config, effectiveNodes, dir);
    if (path.isEmpty) {
      return 'ERROR: ${benchRecorder.lastError ?? 'start failed'}';
    }
    feedServer.recording = true;
    notifyListeners();
    return path;
  }

  /// Stop the bench recording and write the session file + sidecars.
  Future<String> stopBenchRecording() async {
    final summary = await benchRecorder.stop();
    feedServer.recording = false;
    notifyListeners();
    return summary;
  }

  /// Feed record_start handler (web client → this node): build the
  /// record config from the command JSON and start recording.
  /// Returns the session path or an `ERROR: ...` string.
  Future<String> _feedRecordStart(Map<String, dynamic> j) async {
    final templateName = '${j['template'] ?? 'movingCrossings'}';
    final template = BenchSessionTemplate.values.firstWhere(
      (t) => t.name == templateName,
      orElse: () => BenchSessionTemplate.movingCrossings,
    );
    (double, double)? point(Object? v) {
      if (v is! List || v.length < 2) return null;
      final x = (v[0] as num?)?.toDouble();
      final y = (v[1] as num?)?.toDouble();
      if (x == null || y == null) return null;
      return (x, y);
    }

    final config = BenchRecordConfig(
      template: template,
      label: '${j['label'] ?? ''}',
      notes: '${j['notes'] ?? ''}',
      waypointA: point(j['waypoint_a']),
      waypointB: point(j['waypoint_b']),
      baselineSeconds: (j['baseline_s'] as num?)?.toInt() ?? 10,
      illuminatorBand: '${j['illuminator_band'] ?? ''}',
    );
    return startBenchRecording(config);
  }

  /// Feed record_stop handler (web client → this node).
  Future<String> _feedRecordStop() => stopBenchRecording();

  /// Start the feed server when polling starts (experimental native
  /// builds only; the web build is a client, never a server).
  Future<void> _maybeStartFeedServer() async {
    if (!kIsExperimentalBuild || kIsWeb) return;
    feedServer.recording = benchRecorder.isRecording;
    feedServerStatus = await feedServer.start(
      onRecordStart: _feedRecordStart,
      onRecordStop: _feedRecordStop,
    );
  }

  /// One live snapshot for the feed clients (what this node already
  /// observes — link states, recent trip context, node count).
  Map<String, dynamic> feedSnapshot() {
    final links = <Map<String, dynamic>>[];
    for (final samples in _latestByPoller.values) {
      for (final s in samples) {
        links.add({
          'link_key': s.linkKey,
          'from': s.fromNode,
          'to': s.toNode,
          'snr_db': s.snr,
          'dip_db': s.dip,
        });
      }
    }
    return {
      'type': 'snapshot',
      't': DateTime.now().toIso8601String(),
      'app_version': kExperimentalVersion,
      'mode': settings.simulatedMode ? 'simulated' : 'live',
      'links': links,
      'events': [
        for (final e in events.take(5))
          {
            't': e.timestamp.toIso8601String(),
            'link_key': e.linkKey,
            'size_estimate': e.sizeEstimate,
          },
      ],
      'nodes': effectiveNodes.length,
      'polling': polling,
      'recording': benchRecorder.isRecording,
    };
  }

  /// Feed the bench recorder + feed clients from one poll cycle's
  /// extras (CSI aggregates, camera motion, SDR sweep peaks). Only
  /// runs while a bench recording is active; never throws.
  void _feedBenchExtras(_DriverPoller p) {
    if (!benchRecorder.isRecording) return;
    try {
      final d = p.driver;
      if (d is GenericSensorDriver) {
        final now = DateTime.now();
        for (final o in d.liveCsiObservations(now)) {
          final key = '${o.sensorId}@${o.timestamp.toIso8601String()}';
          if (_seenCsi.add(key)) benchRecorder.recordCsi(o);
        }
        if (_seenCsi.length > 5000) _seenCsi.clear();
      }
      if (d is SdrDriver) {
        for (final s in d.latestSweepSteps) {
          final key = '${s.sweepId}:${s.stepIndex}';
          if (_seenSweep.add(key)) benchRecorder.recordSweep(s);
        }
        if (_seenSweep.length > 5000) _seenSweep.clear();
      }
    } catch (_) {}
  }

  /// Replay a recording through the live detector pipeline: stops live
  /// pollers, runs the CSV on its own clock with a fresh tripwire.
  Future<void> startReplay(String path, {double speed = 1.0}) async {
    // Claim replaying BEFORE any await: Fetch traffic auto-starts
    // live polling, and a datagram in the recorder-stop window
    // would mix live pollers into the replay session.
    replaying = true;
    stop();
    // A recording in progress would swallow the replayed samples into
    // its tuning CSV (they flow through _tickPoller). Stop it first —
    // replaying over an active recording is never what the operator
    // meant.
    if (recorder.isRecording) {
      await recorder.stop();
    }
    _tripwire = _newTripwire();
    _tracker.reset();
    _clearTrackState();
    history.clear();
    events.clear();
    _latestByPoller.clear();
    _lastSampleTs.clear();
    final driver = ReplayDriver(path: path, speed: speed);
    _addPoller(
      RadioConfig(
        driverId: 'replay',
        address: path,
        label: 'REPLAY ${speed}x',
        pollInterval: 0.25,
      ),
      driver,
    );
    polling = true;
    connectionLabel = 'Replaying recording…';
    notifyListeners();
    for (final p in _pollers) {
      _tickPoller(p);
      p.timer = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => _tickPoller(p),
      );
    }
    // Dead-man check, same as start(): a frozen replay must not leave
    // the banner stuck. stop()/stopReplay() already cancel it.
    _watchdog = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _watchdogTick(),
    );
  }

  void stopReplay() {
    replaying = false;
    // Operator pressed STOP REPLAY: Fetch traffic must not
    // immediately auto-start live monitoring under them.
    stop(operator: true);
    connectionLabel = 'Idle — press Start';
    notifyListeners();
  }

  /// [operator] true only from the STOP button: records the explicit
  /// stop so Fetch-traffic auto-start does not immediately undo it.
  /// Internal restarts (start/settings/replay) pass false.
  void stop({bool operator = false}) {
    if (operator) _operatorStopped = true;
    // Experimental: stop serving the feed, and finish any bench
    // recording so the session file is written, not lost.
    if (benchRecorder.isRecording) unawaited(stopBenchRecording());
    unawaited(feedServer.stop());
    _startPending = false;
    // Home discovery keeps listening after Stop: the list stays
    // live (a radio plugged in while idle is still auto-added) —
    // only the pollers stop. The sync runs at the END of stop(),
    // after the pollers clear, so ad-hoc rows (SIMULATED mesh)
    // vanish instead of lingering.
    // The throw point belongs to the Fetch session: once Fetch
    // polling stops, the recorded throw position goes stale (the
    // ball may have been picked up, re-thrown, or packed away), so
    // a later session must never speak directions from an old
    // throw. No time expiry — a legitimate all-day stakeout keeps
    // the ball at the throw point while polling runs. Note start()
    // routes through stop(), so a restart clears it too; the
    // operator re-marks the throw on the new session.
    if (_pollers.any((p) => p.driver is FetchDriver)) {
      throwPoint = null;
      throwPointError = null;
    }
    for (final p in _pollers) {
      p.timer?.cancel();
      try {
        p.driver.dispose();
      } catch (_) {}
    }
    _pollers.clear();
    _latestByPoller.clear();
    _watchdog?.cancel();
    _watchdog = null;
    _zmetaFixTimer?.cancel();
    _zmetaFixTimer = null;
    _zmetaHeartbeatTimer?.cancel();
    _zmetaHeartbeatTimer = null;
    _cloudflareRecheckTimer?.cancel();
    _cloudflareRecheckTimer = null;
    _zerotierRecheckTimer?.cancel();
    _zerotierRecheckTimer = null;
    _simDriver = null;
    polling = false;
    _syncHomeConfigs();
    notifyListeners();
  }

  /// One driver's poll cycle. Each driver runs on its own timer so a
  /// slow SNMP radio can't stall a fast Silvus poll.
  Future<void> _tickPoller(_DriverPoller p) async {
    if (p.busy || !polling) return;
    p.busy = true;
    try {
      final raw = await p.driver.poll();
      _collectSensorObservations(p);
      // The poller may have been stopped or replaced (settings change,
      // restart) while this poll was in flight. Its samples belong to a
      // session that no longer exists; don't let them into the new one.
      if (!polling || !_pollers.contains(p)) return;
      // Replayed samples never enter a recording: the tuning CSV must
      // hold live sensor data only.
      if (recorder.isRecording && !replaying) {
        for (final r in raw) {
          recorder.record(r);
        }
      }
      // Experimental bench recording: the same raw samples, with
      // dip_db + truth added by the bench recorder (recorder.dart
      // alone cannot feed the benches). Never during replay.
      if (benchRecorder.isRecording && !replaying) {
        for (final r in raw) {
          benchRecorder.recordLink(r);
        }
      }
      _feedBenchExtras(p);
      p.status.lastPoll = DateTime.now();
      p.status.linkCount = raw.length;
      p.status.eventsHeard = p.driver.eventsHeard;
      // Only drivers whose empty poll means "broken" get an error
      // here. Display-only drivers (Fetch, Camera) never emit links
      // — their silence is normal, and flagging it would permanently
      // poison deployment health (see RadioDriver.emptyPollIsError).
      p.status.error =
          raw.isEmpty && p.driver.emptyPollIsError ? p.driver.emptyHint : null;

      final enrichedAll = <LinkSample>[];
      for (final r in raw) {
        final prevTs = _lastSampleTs[r.linkKey];
        if (prevTs != null && r.timestamp.isAtSameMomentAs(prevTs)) {
          // Replay of a reading already processed: keep it as current
          // evidence but don't run it through the tripwire again.
          final hist = history[r.linkKey];
          if (hist != null && hist.isNotEmpty) enrichedAll.add(hist.last);
          continue;
        }
        _lastSampleTs[r.linkKey] = r.timestamp;
        // Unauthenticated Meshtastic samples are UNTRUSTED fusion
        // input: a spoofed/unsigned packet must never trip the
        // tripwire (corroborate/upgrade, never veto — see the
        // Meshtastic hygiene doc and the v0.31.0 CHANGELOG). They
        // are still recorded to history below so the link stays
        // visible as evidence, but they skip `_tripwire.process`
        // entirely — no enrichment, so history carries the raw
        // sample (dip 0, baseline/threshold NaN) and the dip-series
        // chart shows no dip for unauthenticated mesh links.
        if (p.driver is MeshtasticDriver && !r.authenticated) {
          enrichedAll.add(r);
          final h = history.putIfAbsent(r.linkKey, () => []);
          h.add(r);
          while (h.length > maxHistory) {
            h.removeAt(0);
          }
          continue;
        }
        final enriched = _tripwire.process(r);
        enrichedAll.add(enriched);
        final h = history.putIfAbsent(enriched.linkKey, () => []);
        h.add(enriched);
        while (h.length > maxHistory) {
          h.removeAt(0);
        }
      }
      _latestByPoller[_pollers.indexOf(p)] = enrichedAll;
      // ARTI online updater (adaptive_baseline_spec.md): runs on every
      // poll, silently. Detection already happened above — ARTI only
      // adapts the reference layer beneath it and never suppresses an
      // alert. Uses the previous fused track (1-cycle lag); the gates
      // are statistical, not control-critical.
      _updateAdaptiveBaseline(enrichedAll);
      if (calibrationState == CalibrationState.calibrating) {
        _accumulateCalibration(enrichedAll);
      }
      _maybeRecordArtiStats();
      final fresh = _tripwire.drainEvents();
      final classified = [
        for (final e in fresh) _classifyEvent(e, p.config.pollInterval),
      ];
      // No audible alert for replayed detections: the operator is
      // rehearsing, not watching a live mesh.
      if (classified.isNotEmpty && !replaying) {
        unawaited(_alert(AlertKind.detection));
      }
      events.insertAll(0, classified);
      // Experimental: trip events are B17 trip data for the bench
      // recording (timestamps + link context).
      if (benchRecorder.isRecording) {
        for (final e in classified) {
          benchRecorder.recordTrip(e);
        }
      }
      // Episodes that ended this poll: the confirm-time event only saw
      // the first couple of polls, so write back the true duration and
      // peak and classify again on the real episode (the model was
      // trained on full-length episodes).
      for (final s in _tripwire.drainClosedEpisodes()) {
        _finalizeEpisode(s, p.config.pollInterval);
      }
      // Replay never exports: replayed detections are stale history,
      // and pushing them to the operational gateway would corrupt
      // fusion. (The fail-closed host/secured gate lives in _emitZmeta.)
      if (settings.zmetaEnabled && classified.isNotEmpty && !replaying) {
        // Emit-only ZMeta export: must never disturb detection.
        unawaited(_emitZmeta(classified));
      }
      if (events.length > 200) {
        events.removeRange(200, events.length);
      }
      _pruneTriage();
      if (!settings.simulatedMode) _ensureNodes(raw);
      // Mesh drivers that report GPS: pin nodes to real geometry.
      final drv = p.driver;
      if (drv is MeshtasticDriver) {
        _applyMeshPositions(drv.meshPositions());
      } else if (drv is Esp32Driver) {
        _applyMeshPositions(drv.meshPositions());
        _applyBeaconCallsigns(drv.beaconCallsigns);
      }
      _updateFusedTrack();
      // Fetch voice alerts: new trip events speak (when enabled,
      // unmuted, not replaying). Never throws, never blocks the tick.
      if (drv is FetchDriver) _maybeAnnounceFetchTrips(drv);
      _refreshConnectionLabel();
      // Experimental: broadcast the live snapshot to web clients.
      // The mesh is untouched — this only publishes what the node
      // already observes.
      if (feedServer.isServing) {
        feedServer.broadcastSnapshot(feedSnapshot());
      }
      error = null;
    } catch (e) {
      if (!_pollers.contains(p)) return;
      p.status.error = 'Poll error: $e';
      // A failed radio must not keep feeding its last batch into the
      // fusion: drop it and re-solve without it.
      _latestByPoller.remove(_pollers.indexOf(p));
      try {
        _updateFusedTrack(force: true);
      } catch (_) {}
      _refreshConnectionLabel();
    } finally {
      p.busy = false;
      notifyListeners();
    }
  }

  /// Deterministic cross-driver fusion: the tracker's grid search runs
  /// on the latest batch from EVERY driver, in one shared coordinate
  /// frame. Dips are baseline-relative per link, so band differences
  /// don't corrupt the geometry — a dip is a dip wherever it happens.
  /// Data association across drivers falls out of the tracker's
  /// continuity logic: detections close in time and space join the
  /// same track.
  void _updateFusedTrack({bool force = false}) {
    final now = DateTime.now();
    // Every radio ticks on its own timer; don't re-solve the whole
    // field once per radio per cycle.
    final last = _lastFuse;
    if (!force && last != null && now.difference(last) < _minFuseGap) {
      return;
    }
    _lastFuse = now;
    // Only samples fresh enough to still be evidence take part. A radio
    // that stops answering ages out here even if nothing clears its batch.
    final all = [
      for (final batch in _latestByPoller.values)
        for (final s in batch)
          if (_isLive(s, now)) s,
    ];
    // Spectrum-band virtual links (SDR energy watch), KrakenSDR
    // bearings, and sensor-bus virtual links feed the tripwire and alerts
    // like any link, but they carry no geometry -- a hot band is not a
    // position, one bearing is a direction not a fix, and a PIR trip is
    // a point event. Keep them out of the position solver, the
    // shadow grid, and the stitcher so they can't drag the track.
    final geo = [
      for (final s in all)
        if (driverOf(s.fromNode) != 'sdr' &&
            driverOf(s.fromNode) != 'kraken' &&
            driverOf(s.fromNode) != 'esp32' &&
            driverOf(s.fromNode) != 'sensor')
          s,
    ];
    track = _tracker.update(
      now: now,
      samples: geo,
      nodes: effectiveNodes,
      dipThreshold: settings.dipThreshold,
      defended: defended,
    );
    shadow = _tracker.shadowGrid(
      samples: geo,
      nodes: effectiveNodes,
      dipThreshold: settings.dipThreshold,
    );
    // Fused RTI disturbance image (rti_imaging_weights_spec): two
    // direction images with area-normalized weights, fused after
    // weighting. Probability mass over the ground plane — an
    // estimated disturbance location, never a located object.
    rtiImage = _tracker.rtiImage(
      samples: geo,
      nodes: effectiveNodes,
      dipThreshold: settings.dipThreshold,
      bandOf: bandChannelOf,
    );
    // Track stitching: the deterministic tracker fuses whatever is
    // disturbed right now; the stitcher watches for handoffs — a new
    // detection on one driver that continues a recently-quiet one on
    // another — and scores P(same mover).
    _stitcher.observe(
      now: now,
      samples: geo,
      nodes: effectiveNodes,
      dipThreshold: settings.dipThreshold,
    );
    if (track != null) {
      // Track stitching, Hungarian batch (v0.30.0): one
      // globally-optimal assignment across all open/closed detections
      // instead of a greedy per-driver max. Results are sorted by
      // confidence descending. The first pair is the
      // highest-confidence pair OF the globally-optimal assignment —
      // not necessarily the single best pair overall, since Hungarian
      // maximizes the TOTAL assignment confidence and can sacrifice
      // the best pair to improve the total. The greedy checkHandoff()
      // stays available for single-driver callers.
      final handoffs = _stitcher.checkHandoffs(now: now);
      if (handoffs.isNotEmpty) {
        final h = handoffs.first;
        track = track!.copyWith(
          stitchLabel:
              '${h.fromDriver.toUpperCase()} → ${h.newDriver.toUpperCase()}',
          stitchConfidence: h.confidence,
        );
      }
    }
    // Gated confidence + consistency (research finding #2): feed the
    // fix-to-fix monitor one fix per update, then merge corroborating
    // sensors into the DISPLAYED confidence only. Detection authority
    // is untouched — the tripwire above already decided what exists.
    final t = track;
    if (t != null) {
      _consistencyMonitor.observe(t.timestamp, t.x, t.y);
      trackConsistency = _consistencyMonitor.snapshot;
      trackConfidence = _mergeTrackConfidence(now, t);
      // CoT output: the track is finalized here; the service drops it
      // when emit is off, unanchored, or below the publish floor.
      _publishCotTrack(t);
    } else {
      _consistencyMonitor.noteGap(now);
      trackConsistency = null;
      trackConfidence = null;
    }
  }

  /// Merge recent sensor observations into the track's displayed
  /// confidence via the gated merger (confidence_merger.dart).
  ///
  /// Only observations that (a) are fresher than every staleness
  /// horizon, (b) come from a healthy source, and (c) geometrically
  /// corroborate the track can contribute — and then only while the
  /// track is internally consistent. Silence is "no opinion": missing
  /// sensors, unknown sensor positions, and geometry misses add
  /// nothing and subtract nothing.
  MergedConfidence _mergeTrackConfidence(DateTime now, TrackEstimate t) {
    final gated = <GatedCorroboration>[];
    final origin = gpsOrigin;
    if (origin != null) {
      for (final o in sensorObservations) {
        final age = now.difference(o.timestamp);
        if (age.isNegative) continue; // clock skew: not evidence
        final horizon = stalenessHorizonFor(o.type);
        if (age > horizon) continue; // stale: the AV-FDTI zero-weight case
        // Resolve the sensor's field position: lat/lon when the
        // observation carries it; VOXL DETECTs resolve through the
        // node's latest usable VIO pose (§7.5) — no usable pose,
        // no vote (silence is the safe default).
        double sensorX;
        double sensorY;
        double? sensorHeading;
        final slat = o.sensorLat;
        final slon = o.sensorLon;
        if (slat != null && slon != null) {
          final m = latLonToMeters(slat, slon, origin.lat, origin.lon);
          sensorX = m.x;
          sensorY = m.y;
          // A DETECT that carries lat/lon still takes its heading
          // from the node's usable VIO pose, so a nose-relative
          // bearing can resolve (same source as the pose-position
          // branch below; position stays lat/lon — only the
          // heading is filled from the pose).
          if (o.type == SensorObsType.detect) {
            sensorHeading =
                _voxlDetectGeometry(o.sensorId, now)?.headingDeg;
          }
        } else if (o.type == SensorObsType.detect) {
          final g = _voxlDetectGeometry(o.sensorId, now);
          if (g == null) continue; // no usable pose: no geometry, no vote
          sensorX = g.x;
          sensorY = g.y;
          sensorHeading = g.headingDeg;
        } else {
          continue; // no geometry, no vote
        }
        final c = o.corroborationFor(t,
            sensorX: sensorX,
            sensorY: sensorY,
            sensorHeadingDeg: sensorHeading);
        if (c.boost <= 0) continue; // silence: never a penalty
        final w = reliabilityGate(
          alignmentQuality: c.quality,
          age: age,
          stalenessHorizon: horizon,
          sourceHealthy: _sensorSourceHealthy(o, now),
        );
        if (w <= 0) continue;
        gated.add(GatedCorroboration(
          sensorId: o.sensorId,
          boost: c.boost,
          gateWeight: w,
          note: c.note,
        ));
      }
    }
    // ELRS Gemini signature: protocol-pattern existence evidence from
    // the SDR bridge (no geometry claimed -- see _elrsCorroborations).
    gated.addAll(_elrsCorroborations(now));
    // CSI motion: upgrade-only corroboration, gated by the per-link
    // health gates (wind / path-loss / imbalance).
    gated.addAll(_csiCorroborations(now, t));
    // Passive Doppler: velocity-consistency evidence; disagreement
    // contributes exactly 0 and never touches C_RF.
    gated.addAll(_dopplerCorroborations(now, t));
    // CoT emitter coincidences: upgrade-only, freshness-weighted,
    // never subtractive (predator_integration_spec.md).
    gated.addAll(_emitterCoincidences(now, t));
    // AryaOS cooperative broadcasts: upgrade-only, freshness-
    // weighted, never subtractive, never originating (aryaos_cot).
    gated.addAll(_cooperativeCoincidences(now, t));
    // WPP-IDP: upgrade-only existence evidence; moving-node events
    // contribute exactly 0 (ego-motion gate).
    gated.addAll(_wppIdpCorroborations(now));
    // ML drone-type guess (contract §4): upgrade-only corroboration
    // from the freshest ML-classified event in this track's window.
    // A likely-noise flag withholds the upgrade (gateWeight exactly
    // 0) while the event itself stays visible — the merger never
    // subtracts.
    final mlType = _freshMlTypeCorroboration(now, t);
    if (mlType != null) gated.add(mlType);
    return mergeTrackConfidence(
      baseConfidence: rfCoreConfidence(linksUsed: t.linksUsed),
      contributions: gated,
      trackConsistent: _consistencyMonitor.consistent,
    );
  }

  /// Freshest ML type-guess corroboration for track [t]
  /// (contract §4).
  ///
  /// Track linkage, stated honestly: [TrackEstimate] carries no link
  /// identities (only a timestamp, a fix position, and a link COUNT),
  /// so the lookup is scoped by the track's own TIME WINDOW — an
  /// event qualifies only if it closed at or before this fix and
  /// within 60 s before it. An event newer than the fix cannot have
  /// fed it; an older one belongs to an earlier fix or a different
  /// target. The 60 s freshness-vs-now check still applies on top.
  ///
  /// Scanning is newest-first (the [events] list is newest-first)
  /// and skips events that produced NO verdict — UNKNOWN, below the
  /// 0.60 merger floor, or missing fields return null from
  /// [mlDroneTypeCorroboration], so a fresh non-verdict no longer
  /// blocks an older qualifying guess. The scan STOPS at the first
  /// event that did produce a verdict, INCLUDING a flagged
  /// zero-weight one: the freshest verdict is the track's type
  /// evidence, and a likely-noise flag on it withholds the upgrade
  /// rather than letting an older guess override it. Returns null
  /// when no event in the window produced a verdict.
  GatedCorroboration? _freshMlTypeCorroboration(
      DateTime now, TrackEstimate t) {
    for (final e in events) {
      if (e.droneType == null) continue;
      // Track window: closed at or before this fix, within 60 s.
      final behindFix = t.timestamp.difference(e.timestamp);
      if (behindFix.isNegative) continue; // closed after this fix
      if (behindFix > const Duration(seconds: 60)) continue;
      final age = now.difference(e.timestamp);
      if (age.isNegative) continue; // clock skew: not evidence
      if (age > const Duration(seconds: 60)) continue; // stale: no vote
      final c = mlDroneTypeCorroboration(e);
      if (c == null) continue; // no verdict: keep looking
      return c;
    }
    return null;
  }

  /// Field position + heading for a VOXL node's DETECTs, from its
  /// latest usable VIO pose — or null when there is none.
  ///
  /// V1 ANCHOR ASSUMPTION: the VIO origin (takeoff point) is taken
  /// to coincide with the GPS origin — the drone launches from the
  /// operator's position. The pose's FRD offsets are rotated into
  /// the field ENU frame by the pose heading (see
  /// [VoxlPoseObservation.fieldOffsetMeters]). If the drone takes
  /// off far from the origin, DETECT bearings corroborate against
  /// a wrong drone position; the ±25° bearing gate and the 0.15
  /// max boost bound the damage, and a GPS position for the drone
  /// (spec §11 follow-up) removes the assumption entirely. A pose
  /// without a heading cannot be rotated, so it yields no geometry.
  ({double x, double y, double headingDeg})? _voxlDetectGeometry(
      String sensorId, DateTime now) {
    final node = voxlNodes[sensorId];
    final pose = node?.usablePoseAt(now);
    if (pose == null) return null;
    final h = pose.headingDeg;
    if (h == null) return null;
    final off = pose.fieldOffsetMeters(h);
    return (x: off.x, y: off.y, headingDeg: h);
  }

  /// CSI corroborations for the merger (esp32_csi_pipeline_spec.md).
  ///
  /// e_csi from the dev_hz band table (weak 0.05 / moderate 0.10 /
  /// strong 0.15); w_csi = freshness · health · quality. Any gate
  /// failure (wind-gated, link-budget-gated, stale, no wind source)
  /// forces the weight to exactly 0 — the AV-FDTI zero-weight case.
  /// While the track is INCONSISTENT all upgrades suspend (merger).
  List<GatedCorroboration> _csiCorroborations(
      DateTime now, TrackEstimate t) {
    final out = <GatedCorroboration>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! GenericSensorDriver) continue;
      for (final o in d.liveCsiObservations(now)) {
        final h = d.csiHealthFor(o.sensorId, now);
        if (!h.enabled) continue; // gated ⇒ weight exactly 0
        final e = csiBoostFor(o.devHz);
        if (e <= 0) continue; // below the noise floor: no claim
        final q = _csiGeometryQuality(o, t);
        final w = reliabilityGate(
          alignmentQuality: q,
          age: now.difference(o.timestamp),
          stalenessHorizon: CsiObservation.stalenessHorizon,
          sourceHealthy: true,
        );
        if (w <= 0) continue;
        out.add(GatedCorroboration(
          sensorId: 'csi:${o.sensorId}',
          boost: e,
          gateWeight: w,
          note: 'CSI ${o.devHz.toStringAsFixed(1)} Hz consistent with '
              'track (link association)',
        ));
      }
    }
    return out;
  }

  /// Geometry-alignment quality for a CSI observation: the motion is
  /// attributed to the sniffed AP link, so quality is the proximity of
  /// the track to the sniffing node (the only endpoint we know).
  /// Heuristic 0..1, documented as such — misalignment ⇒ ~0 weight.
  double _csiGeometryQuality(CsiObservation o, TrackEstimate t) {
    final lat = o.sensorLat;
    final lon = o.sensorLon;
    final origin = gpsOrigin;
    if (lat == null || lon == null || origin == null) return 0.0;
    final m = latLonToMeters(lat, lon, origin.lat, origin.lon);
    final dx = t.x - m.x;
    final dy = t.y - m.y;
    final dist = math.sqrt(dx * dx + dy * dy);
    return (1 - dist / 60.0).clamp(0.0, 1.0);
  }

  /// Doppler corroborations for the merger
  /// (doppler_refinement_spec.md): velocity-consistency evidence,
  /// boost 0.10. w_dop = freshness · health · quality; ref-unlocked ⇒
  /// 0; disagreement or sub-bar ⇒ exactly 0 (never subtractive).
  List<GatedCorroboration> _dopplerCorroborations(
      DateTime now, TrackEstimate t) {
    final out = <GatedCorroboration>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! SdrDriver) continue;
      final sx = d.stationX, sy = d.stationY, ex = d.enbX, ey = d.enbY;
      if (sx == null || sy == null || ex == null || ey == null) {
        continue; // unconfigured stations: the correlator abstains
      }
      final v = DopplerCorrelator.correlate(
        track: t,
        refs: d.recentDopplerRefs,
        now: now,
        radioX: sx,
        radioY: sy,
        enbX: ex,
        enbY: ey,
      );
      if (!v.qualified) continue; // disagreement ⇒ exactly 0
      final newest = v.newestAgreementAt;
      final age = newest == null
          ? DopplerCorrelator.agreementWindow
          : now.difference(newest);
      final w = reliabilityGate(
        alignmentQuality: v.score,
        age: age,
        stalenessHorizon: kDopplerStalenessHorizon,
        sourceHealthy: _sdrSourceHealthy(now),
      );
      if (w <= 0) continue;
      out.add(GatedCorroboration(
        sensorId: 'doppler:${d.host}:${d.port}',
        boost: kDopplerBoost,
        gateWeight: w,
        note: 'Doppler radial velocity consistent with track '
            '(${v.agreements} agreements)',
      ));
    }
    return out;
  }

  /// WPP-IDP corroborations for the merger
  /// (passive_radar_wpp_idp_spec.md): upgrade-only existence evidence,
  /// boost 0.10. Moving-node events contribute exactly 0 (ego-motion
  /// gate); micro-Doppler is never identity (Kozlov constraint).
  List<GatedCorroboration> _wppIdpCorroborations(DateTime now) {
    final out = <GatedCorroboration>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! SdrDriver) continue;
      for (final w in d.recentWppIdp) {
        // Ego-motion gate: moving-node events contribute exactly 0.
        if (!w.mergesIntoConfidence) continue;
        final age = now.difference(w.t);
        if (age.isNegative || age > kWppIdpStalenessHorizon) continue;
        // Quality from strength over a 3 dB floor (starting estimate).
        final q = ((w.strength - 3.0) / 12.0).clamp(0.0, 1.0);
        final gw = reliabilityGate(
          alignmentQuality: q,
          age: age,
          stalenessHorizon: kWppIdpStalenessHorizon,
          sourceHealthy: _sdrSourceHealthy(now),
        );
        if (gw <= 0) continue;
        final a = w.assess();
        out.add(GatedCorroboration(
          sensorId: 'wpp_idp:${w.radio}',
          boost: kWppIdpBoost,
          gateWeight: gw,
          note: a.label + (a.rcsMismatch ? ' — RCS MISMATCH FLAGGED' : ''),
        ));
      }
    }
    return out;
  }

  /// Source health for one observation: the producing driver must be
  /// alive with recent data, otherwise its evidence is unmeasurable —
  /// exactly the "degraded modality" AV-FDTI's gate removes.
  bool _sensorSourceHealthy(SensorObservation o, DateTime now) {
    if (o.type == SensorObsType.motion) {
      // Camera path: healthy when the integration is enabled and has
      // produced motion recently (the camera driver owns its cadence).
      return cameraSettings.enabled &&
          _cameraDriver
              .recentMotion(const Duration(seconds: 90))
              .isNotEmpty;
    }
    // Sensor-bus path: the bus driver must have polled recently.
    for (final p in _pollers) {
      if (p.driver.driverId == 'sensor' && p.config.enabled) {
        final lp = p.status.lastPoll;
        return lp != null &&
            now.difference(lp) < const Duration(seconds: 90);
      }
    }
    return false;
  }

  /// Clear all track-derived display state (settings change, session
  /// start, replay start). The monitor resets too — a new session's
  /// velocity state starts clean.
  void _clearTrackState() {
    track = null;
    trackConfidence = null;
    trackConsistency = null;
    rtiImage = const [];
    _consistencyMonitor.reset();
  }

  // ---- Adaptive baseline (ARTI) + guided calibration ----

  /// Band/channel label for calibration and imaging tables: SDR
  /// virtual links carry `sdr:band-<label>`; mesh links are 'mesh'.
  static String bandChannelOf(String linkKey) {
    final m = RegExp(r'sdr:band-([a-z0-9]+)', caseSensitive: false)
        .firstMatch(linkKey);
    if (m != null) return m.group(1)!;
    return 'mesh';
  }

  /// Feed one poll's enriched samples through the ARTI updater.
  void _updateAdaptiveBaseline(List<LinkSample> samples) {
    final now = DateTime.now();
    final arti = <ArtiSample>[];
    for (final s in samples) {
      final level = s.snr;
      if (level == null || !level.isFinite) continue;
      final th = s.effectiveThreshold(settings.dipThreshold);
      final ch = bandChannelOf(s.linkKey);
      for (final dir in const ['dip', 'rise']) {
        arti.add(ArtiSample(
          linkKey: s.linkKey,
          channel: ch,
          direction: dir,
          level: level,
          madThreshold: th,
        ));
      }
    }
    _adaptive.update(
      now: now,
      samples: arti,
      tracks: track == null ? const [] : [track!],
      nodes: effectiveNodes,
      heldLinks: _tripwire.heldLinkPolls,
    );
  }

  /// Collect static RSS into the guided routine's accumulator while
  /// calibrating. Only nodes flagging `calib` in their beacon count
  /// toward the fit (a node mid-reboot must not contaminate it);
  /// mesh (non-ESP32) links are always eligible — except
  /// unauthenticated Meshtastic samples, which are UNTRUSTED: a
  /// spoofed dip during calibration must not bias that link's median
  /// or the path-loss fit (same gate as the tripwire, see
  /// `_tickPoller`).
  void _accumulateCalibration(List<LinkSample> samples) {
    final calibNodes = <String>{};
    for (final p in _pollers) {
      final d = p.driver;
      if (d is Esp32Driver) calibNodes.addAll(d.calibNodes);
    }
    for (final s in samples) {
      final level = s.snr;
      if (level == null || !level.isFinite) continue;
      if (driverOf(s.fromNode) == 'meshtastic' && !s.authenticated) {
        continue;
      }
      if (driverOf(s.fromNode) == 'esp32' &&
          !calibNodes.contains(s.fromNode.replaceFirst('esp32:', ''))) {
        continue;
      }
      _adaptive.observeCalibration(
        linkKey: s.linkKey,
        channel: bandChannelOf(s.linkKey),
        rssi: level,
      );
    }
    if (track == null) _calibQuietPolls++;
  }

  /// Throttled ARTI runtime-stats persistence (1/min aggregates).
  void _maybeRecordArtiStats() {
    final now = DateTime.now();
    final last = _lastArtiStatsAt;
    if (last != null &&
        now.difference(last) < const Duration(seconds: 60)) {
      return;
    }
    _lastArtiStatsAt = now;
    unawaited(recorder.recordJson(_adaptive.stats.toJson(now)));
  }

  /// Begin the deploy-time guided "Dial it in" routine. The operator
  /// emplaces nodes, taps Calibrate, stands clear 30–60 s, then nudges
  /// the named worst node and taps Re-measure until fade levels stop
  /// improving (or Done). Degraded mode runs on whatever quiet the
  /// tactical situation allows, and says so.
  void startCalibration({bool degradedMode = false}) {
    _adaptive.beginGuidedCalibration(degraded: degradedMode);
    calibrationState = CalibrationState.calibrating;
    _calibStartAt = DateTime.now();
    _calibQuietPolls = 0;
    calibrationNote = degradedMode
        ? 'DEGRADED MODE — running on whatever quiet is available; '
            'fade levels are provisional'
        : 'VACANT WINDOW — keep the area clear for 30–60 s';
    notifyListeners();
  }

  /// One nudge/re-measure round done (operator moved the named node).
  void calibrationNudgeRound() {
    _adaptive.nudgeRound();
    notifyListeners();
  }

  /// Finish the routine: fit path loss, rank links by fade level, set
  /// mu_calib anchors, persist the calibration record.
  Future<void> finishCalibration() async {
    final start = _calibStartAt;
    final vacantSecs = start == null
        ? 0.0
        : _calibQuietPolls * settings.pollInterval;
    final record = _adaptive.finishGuidedCalibration(
      nodes: effectiveNodes,
      vacantSecs: vacantSecs,
    );
    _calibStartAt = null;
    if (record == null) {
      calibrationState = CalibrationState.idle;
      calibrationNote = 'NO SAMPLES COLLECTED — routine discarded';
    } else {
      lastCalibration = record;
      calibrationState = record.degraded
          ? CalibrationState.degraded
          : CalibrationState.stable;
      calibrationNote = record.degraded
          ? 'CALIBRATED (DEGRADED MODE) — ${record.links.length} link-channels'
          : 'CALIBRATED — ${record.links.length} link-channels, '
              'worst: ${record.worstFirst.isEmpty ? '—' : record.worstFirst.first.link}';
      unawaited(recorder.recordJson(record.toJson()));
    }
    notifyListeners();
  }

  /// Abort the routine without anchoring anything.
  void cancelCalibration() {
    _adaptive.cancelGuidedCalibration();
    calibrationState = CalibrationState.idle;
    calibrationNote = null;
    _calibStartAt = null;
    notifyListeners();
  }

  /// Worst-link ranking for the guided routine: worst fade first.
  List<CalibrationLink> get calibrationWorstLinks =>
      lastCalibration?.worstFirst ?? const [];

  /// Owning-node summary for the ranked list, e.g.
  /// "RAPTOR-2 owns 4 of the 5 worst links".
  String get calibrationOwnerSummary {
    final worst = calibrationWorstLinks.take(5).toList();
    if (worst.isEmpty) return '';
    final counts = <String, int>{};
    for (final l in worst) {
      for (final id in l.link.split(' → ')) {
        counts[id] = (counts[id] ?? 0) + 1;
      }
    }
    final top = counts.entries
        .reduce((a, b) => a.value >= b.value ? a : b);
    final name = nodePositions[top.key]?.displayName ?? top.key;
    return '$name owns ${top.value} of the ${worst.length} worst links';
  }

  /// ARTI suspect links (divergence safeguard froze them).
  Set<String> get suspectLinks => _adaptive.suspectLinkKeys;

  // ---- CSI / Doppler / WPP-IDP evidence lines + merger wiring ----

  /// CSI evidence lines for the evidence view. Honesty wording only:
  /// "Possible … consistent with …" — never identity.
  List<String> get csiEvidenceLines {
    final now = DateTime.now();
    final lines = <String>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! GenericSensorDriver) continue;
      for (final o in d.liveCsiObservations(now)) {
        final h = d.csiHealthFor(o.sensorId, now);
        final band = csiBoostFor(o.devHz);
        if (band <= 0) continue;
        final cls = switch (o.band) {
          CsiBand.smallMover => 'small-mover',
          CsiBand.personAnimal => 'person/animal-class',
          CsiBand.vehicleClass => 'vehicle-class',
          CsiBand.noise => 'noise',
        };
        lines.add(h.enabled
            ? 'Possible $cls disturbance (CSI ${o.devHz.toStringAsFixed(1)} Hz) — '
                'consistent with motion on the sniffed link'
            : 'CSI ${o.devHz.toStringAsFixed(1)} Hz on ${o.sensorId} — '
                'gated (${h.reason}); contributes nothing');
      }
      final flips = d.csiGateEvents;
      for (final g in flips.skip(
          flips.length > 3 ? flips.length - 3 : 0)) {
        lines.add(g);
      }
    }
    return lines;
  }

  /// Doppler evidence lines for the evidence view.
  List<String> get dopplerEvidenceLines {
    final now = DateTime.now();
    final lines = <String>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! SdrDriver) continue;
      final refs = d.recentDopplerRefs;
      if (refs.isEmpty) continue;
      final locked = refs.where((r) => r.refLocked).toList();
      if (locked.length < refs.length) {
        lines.add('Doppler reference unlocked on ${d.host}:${d.port} — '
            'no coherent measurement, contributes nothing');
      }
      final t = track;
      final sx = d.stationX, sy = d.stationY, ex = d.enbX, ey = d.enbY;
      if (t == null || sx == null || sy == null || ex == null || ey == null) {
        continue;
      }
      final v = DopplerCorrelator.correlate(
        track: t,
        refs: refs,
        now: now,
        radioX: sx,
        radioY: sy,
        enbX: ex,
        enbY: ey,
      );
      if (v.qualified) {
        lines.add('Doppler radial velocity consistent with track '
            '(${v.agreements} agreement${v.agreements == 1 ? '' : 's'})');
      } else if (v.agreements > 0) {
        lines.add('Doppler peaks present but below the agreement bar — '
            'contributes nothing (disagreement never downgrades a track)');
      }
    }
    return lines;
  }

  /// WPP-IDP evidence lines for the evidence view.
  List<String> get wppIdpEvidenceLines {
    final now = DateTime.now();
    final lines = <String>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! SdrDriver) continue;
      for (final w in d.recentWppIdp) {
        if (now.difference(w.t) > SdrDriver.wppIdpWindow) continue;
        if (!w.nodeStatic) {
          lines.add('WPP-IDP detection from moving node ${w.radio} — '
              'R&D logging only, contributes nothing (ego-motion gate)');
          continue;
        }
        final a = w.assess();
        lines.add(a.label +
            (a.rcsMismatch ? ' — RCS MISMATCH FLAGGED' : ''));
      }
    }
    return lines;
  }

  /// EXPERIMENTAL PMR monitor lines for the evidence sheet's monitor
  /// section (readings log + alert lines). Alerts first, then recent
  /// readings, capped so the section stays readable. This getter is
  /// the ONLY place PMR surfaces in the app: PMR is deliberately NOT
  /// wired into the confidence merger, the tripwire, tracks, or any
  /// veto. A low PMR is consistent with preamble interference, never
  /// a confirmed jamming verdict — the display wording in
  /// [PmrReading.displayLabel] enforces that.
  List<String> get pmrMonitorLines {
    final now = DateTime.now();
    final alerts = <String>[];
    final readings = <String>[];
    for (final p in _pollers) {
      final d = p.driver;
      if (d is! SdrDriver) continue;
      for (final r in d.recentPmrReadings) {
        if (now.difference(r.t) > SdrDriver.pmrWindow) continue;
        if (r.alert) {
          alerts.add(r.displayLabel);
        } else {
          readings.add(r.displayLabel);
        }
      }
    }
    final lines = <String>[...alerts, ...readings];
    if (lines.length > 12) return lines.sublist(0, 12);
    return lines;
  }

  /// Operator-configured station data for the Doppler correlator
  /// (field-local meters): the SDR radio's position and the LTE eNB's
  /// position. Without both, the correlator abstains.
  void setSdrStation({
    required double stationX,
    required double stationY,
    required double enbX,
    required double enbY,
  }) {
    for (final p in _pollers) {
      final d = p.driver;
      if (d is SdrDriver) {
        d.stationX = stationX;
        d.stationY = stationY;
        d.enbX = enbX;
        d.enbY = enbY;
      }
    }
    notifyListeners();
  }

  /// Last phone GPS fix, exposed for status readouts (SDR AUTO
  /// station, Settings). Null until the first successful fix.
  ({double lat, double lon, double altM, double accuracyM, DateTime at})?
      get lastPhoneFix => _lastPhoneFix;

  /// The auto-station position currently applied to the drivers, so a
  /// fresh phone fix only re-arms the geometry when the device has
  /// actually moved (> 25 m) — not on every fix refresh.
  ({double lat, double lon})? _appliedAutoStation;
  bool _autoStationRefreshInFlight = false;

  /// Human status for the Doppler geometry, shown in Settings.
  String get sdrGeometryStatus {
    final s = settings;
    final elat = s.sdrEnbLat, elon = s.sdrEnbLon;
    if (elat == null || elon == null) {
      return 'NOT CONFIGURED — THE DOPPLER CORRELATOR ABSTAINS UNTIL '
          'THE eNB IS SET (eNB POSITION IS ALWAYS MANUAL)';
    }
    if (s.sdrAutoStation) {
      final applied = _appliedAutoStation;
      if (applied == null) {
        return 'AUTO STATION — WAITING FOR A PHONE GPS FIX; '
            'CORRELATOR ABSTAINS UNTIL IT LANDS';
      }
      final fix = _lastPhoneFix;
      final acc = fix == null
          ? ''
          : ' (±${fix.accuracyM.toStringAsFixed(0)} M)';
      // Armed on a fix that has since gone stale: say so — the
      // geometry on the drivers is last-known, not current.
      if (fix != null && DateTime.now().difference(fix.at).inMinutes >= 30) {
        return 'AUTO STATION FROM PHONE GPS$acc — FIX STALE '
            '(${DateTime.now().difference(fix.at).inMinutes} MIN OLD); '
            'GEOMETRY IS LAST-KNOWN UNTIL A FRESH FIX LANDS';
      }
      final coarse = fix != null && fix.accuracyM > 100
          ? ' — COARSE FIX, GEOMETRY IS ROUGH'
          : '';
      return 'AUTO STATION FROM PHONE GPS$acc — CORRELATOR ARMED; '
          'eNB MANUAL$coarse';
    }
    if (s.sdrStationLat == null || s.sdrStationLon == null) {
      return 'NOT CONFIGURED — SET THE STATION OR TURN ON AUTO STATION';
    }
    return 'MANUAL GEOMETRY — CORRELATOR ARMED';
  }

  /// Push the persisted SDR station / LTE eNB geometry (Settings → SDR
  /// station) to the SDR drivers for the Doppler correlator.
  ///
  /// Lat/lon → field-local meters via the GPS field origin when one is
  /// set; otherwise the station itself is the local origin (0,0) and
  /// the eNB is placed relative to it. No-op until the station and the
  /// eNB are both known — the correlator abstains without them
  /// (silence, never a guess). Called on start() so a restart re-arms
  /// the persisted geometry, and after settings are saved.
  ///
  /// AUTO station (settings.sdrAutoStation): the station is the
  /// device's own GPS fix instead of the hand-entered coordinates
  /// (kept untouched underneath). A fix older than 30 min does not
  /// arm the correlator; a missing/stale fix kicks a refresh and the
  /// apply retries when it lands.
  void applySdrStationFromSettings() =>
      _applySdrStation(allowKick: true);

  void _applySdrStation({required bool allowKick}) {
    final s = settings;
    var slat = s.sdrStationLat;
    var slon = s.sdrStationLon;
    final elat = s.sdrEnbLat;
    final elon = s.sdrEnbLon;
    if (elat == null || elon == null) return;
    if (s.sdrAutoStation) {
      final fix = _lastPhoneFix;
      final fresh = fix != null &&
          DateTime.now().difference(fix.at).inMinutes < 30 &&
          fix.lat.isFinite &&
          fix.lon.isFinite;
      if (!fresh) {
        // One kick per apply chain: the refresh completion re-applies
        // with allowKick=false, so a failed fix can't loop forever.
        if (allowKick) _kickAutoStationRefresh();
        return;
      }
      final applied = _appliedAutoStation;
      if (applied != null) {
        final moved =
            latLonToMeters(fix.lat, fix.lon, applied.lat, applied.lon);
        final distM = math.sqrt(moved.x * moved.x + moved.y * moved.y);
        if (distM < 25) {
          // Already armed at (nearly) this spot — keep the applied
          // position so the geometry doesn't jitter with GPS noise.
          slat = applied.lat;
          slon = applied.lon;
        } else {
          slat = fix.lat;
          slon = fix.lon;
          _appliedAutoStation = (lat: fix.lat, lon: fix.lon);
        }
      } else {
        slat = fix.lat;
        slon = fix.lon;
        _appliedAutoStation = (lat: fix.lat, lon: fix.lon);
      }
    } else {
      _appliedAutoStation = null;
    }
    if (slat == null || slon == null) return;
    final origin = gpsOrigin;
    final refLat = origin?.lat ?? slat;
    final refLon = origin?.lon ?? slon;
    final st = latLonToMeters(slat, slon, refLat, refLon);
    final en = latLonToMeters(elat, elon, refLat, refLon);
    setSdrStation(
      stationX: st.x,
      stationY: st.y,
      enbX: en.x,
      enbY: en.y,
    );
  }

  /// Refresh the phone fix for AUTO station mode, then re-apply.
  /// In-flight guarded; failures leave the correlator abstaining.
  void _kickAutoStationRefresh() {
    if (_autoStationRefreshInFlight) return;
    _autoStationRefreshInFlight = true;
    unawaited(refreshPhoneFix().whenComplete(() {
      _autoStationRefreshInFlight = false;
      if (settings.sdrAutoStation) _applySdrStation(allowKick: false);
    }));
  }

  DateTime? _lastFuse;
  static const _minFuseGap = Duration(milliseconds: 100);

  /// How long a sample from [driverId] stays valid: four poll intervals
  /// of that driver's slowest radio, but never under 2 s (or whatever the
  /// driver itself declares via [RadioDriver.sampleMaxAge]).
  Duration _staleAfter(String driverId) {
    var secs = 2.0;
    for (final p in _pollers) {
      if (p.config.driverId == driverId) {
        secs = math.max(secs, p.config.pollInterval * 4);
        final m = p.driver.sampleMaxAge;
        if (m != null) secs = math.max(secs, m.inMilliseconds / 1000.0);
      }
    }
    return Duration(milliseconds: (secs * 1000).round());
  }

  bool _isLive(LinkSample s, DateTime now) =>
      now.difference(s.timestamp) <= _staleAfter(driverOf(s.fromNode));

  void _refreshConnectionLabel() {
    if (settings.simulatedMode) {
      connectionLabel = 'SIMULATED LINK DATA';
      return;
    }
    final links =
        _pollers.fold<int>(0, (a, p) => a + p.status.linkCount);
    connectionLabel =
        'Live · ${_pollers.length} radio(s), $links link direction(s)';
  }

  /// Run the embedded classifier over a freshly closed crossing event.
  /// The tripwire stays the detector — this only attaches a heuristic
  /// label (with confidence) describing the disturbance shape.
  void _finalizeEpisode(EpisodeSummary s, double pollInterval) {
    final i = events.indexWhere(
        (e) => e.linkKey == s.linkKey && e.timestamp == s.confirmedAt);
    if (i < 0) return;
    final old = events[i];
    final peak = s.peak > old.dipDepth ? s.peak : old.dipDepth;
    final dur =
        s.durationSecs > old.durationSecs ? s.durationSecs : old.durationSecs;
    final next = old.copyWith(
      dipDepth: peak,
      durationSecs: dur,
      sizeEstimate: peak < 10 ? 'S' : peak < 20 ? 'M' : 'L',
      viaVariance: old.viaVariance || s.viaVariance,
    );
    events[i] = _classifyEvent(next, pollInterval);
  }

  /// Run the embedded classifiers over a freshly closed crossing event.
  /// The tripwire stays the detector — these only attach heuristic
  /// labels (with confidence) describing the disturbance shape.
  ///
  /// All three models run on the SAME dip series and mesh context
  /// (SDR driver excluded, same guard as the disturbance classifier).
  /// Each model is independent: a null model or an exception leaves
  /// that model's fields unset and the event otherwise unchanged.
  CrossingEvent _classifyEvent(CrossingEvent e, double pollInterval) {
    // Per-event containment (contract §4): the whole body runs
    // inside one try/catch so a preamble failure (NaN/inf
    // durationSecs, pollInterval == 0 -> Infinity.round() throws)
    // returns the event unclassified instead of propagating into
    // _tickPoller and dropping the entire poll batch. The three
    // per-model blocks keep their own guards as well, so one model
    // failing still lets the others attach their results.
    try {
    // The models were trained on mesh-link dips. A spectrum band's
    // energy rise is a different physical thing; a PASSING/LINGERING
    // label on it would be a confident-looking guess about the wrong
    // signal.
    if (driverOf(e.linkKey) == 'sdr') return e;
    final h = history[e.linkKey];
    if (h == null || h.length < 4) return e;
    final n =
        (e.durationSecs / pollInterval).round().clamp(4, h.length);
    final dips =
        h.sublist(h.length - n).map((s) => s.dip).toList();
    final threshold = h.last.effectiveThreshold(settings.dipThreshold);
    final now = DateTime.now();
    final activeDrivers = <String>{};
    var simulLinks = 0;
    history.forEach((key, samples) {
      if (samples.isEmpty || driverOf(key) == 'sdr') return;
      final last = samples.last;
      if (last.isDisturbed(settings.dipThreshold) &&
          now.difference(last.timestamp).inSeconds < 5) {
        simulLinks++;
        activeDrivers.add(driverOf(last.linkKey));
      }
    });
    final crossDriver = activeDrivers.length > 1;
    final meshLinks =
        history.keys.where((k) => driverOf(k) != 'sdr').length;

    var out = e;
    final clf = _classifier;
    if (clf != null) {
      try {
        final features = extractDisturbanceFeatures(
          dips: dips,
          threshold: threshold,
          durationSecs: e.durationSecs,
          simulLinks: simulLinks,
          crossDriver: crossDriver,
          meshLinks: meshLinks,
        );
        final (label, conf) = clf.classify(features);
        if (conf > 0) out = out.copyWith(aiLabel: label, aiConfidence: conf);
      } catch (_) {
        // Model had no answer: attach no label, event unchanged.
      }
    }
    final typeClf = _droneTypeClassifier;
    if (typeClf != null) {
      try {
        final features = extractDroneTypeFeatures(
          dips: dips,
          threshold: threshold,
          durationSecs: e.durationSecs,
          simulLinks: simulLinks,
          crossDriver: crossDriver,
          meshLinks: meshLinks,
          sizeEstimate: e.sizeEstimate,
        );
        final (label, conf) = typeClf.classify(features);
        if (conf > 0) {
          out = out.copyWith(droneType: label, droneTypeConfidence: conf);
        }
      } catch (_) {
        // Model had no answer: attach no type guess, event unchanged.
      }
    }
    final noise = _noiseFilter;
    if (noise != null) {
      try {
        final features = extractNoiseFeatures(
          dips: dips,
          threshold: threshold,
          durationSecs: e.durationSecs,
          simulLinks: simulLinks,
          crossDriver: crossDriver,
          viaVariance: e.viaVariance,
          direction: e.direction,
        );
        final score = noise.noiseScore(features);
        if (score.isFinite) out = out.copyWith(noiseScore: score);
      } catch (_) {
        // Model had no answer: attach no noise score, event unchanged.
      }
    }
    return out;
    } catch (_) {
      // Preamble (or any unguarded step) failed: return the event
      // exactly as it arrived — unclassified, tripwire data intact.
      return e;
    }
  }

  /// ZMeta export (emit-only): one OBSERVATION_EVENT per crossing, plus
  /// an INFERENCE_EVENT when the embedded classifier labeled it. Never
  /// throws — a down gateway must not disturb detection.
  ///
  /// Two hard gates before anything leaves the device:
  /// - fail-closed security: a non-local gateway without the operator's
  ///   WireGuard attestation ([AppSettings.zmetaSecured]) gets nothing;
  ///   loopback targets ([zmetaIsLocalHost]) need no tunnel;
  /// - replay: replayed detections are stale history and are never
  ///   exported to the operational gateway (also guarded at the call
  ///   site — belt and suspenders).
  Future<void> _emitZmeta(List<CrossingEvent> evts) async {
    if (replaying) return;
    if (!_zmetaEmitAllowed()) return;
    _zmetaQueue.addAll(evts);
    if (_emitting) return; // the in-flight drain picks these up
    _emitting = true;
    try {
      while (_zmetaQueue.isNotEmpty) {
        final batch = _zmetaQueue.toList();
        _zmetaQueue.clear();
        await _sendZmetaBatch(batch);
      }
    } finally {
      _emitting = false;
    }
  }

  /// One serialized batch of ZMeta events over UDP. Never throws.
  Future<void> _sendZmetaBatch(List<CrossingEvent> evts) async {
    try {
      final send = _zmetaSendFn();
      final platform = settings.zmetaPlatformId.trim().isEmpty
          ? 'outride-mesh-1'
          : settings.zmetaPlatformId.trim();
      for (final e in evts) {
        final rf = _zmetaRf(e.linkKey);
        if (rf == null) continue; // refuse rather than fabricate
        final obs = zmetaObservation(
          platformId: platform,
          sensorId: e.linkKey,
          ts: e.timestamp,
          linkKey: e.linkKey,
          driverId: driverOf(e.linkKey.split(' → ').first),
          dipDepthDb: e.dipDepth,
          direction: e.direction,
          durationSecs: e.durationSecs,
          sizeEstimate: e.sizeEstimate,
          freqHz: rf.freqHz,
          bwHz: rf.bwHz,
          viaVariance: e.viaVariance,
          energyDbfs: rf.energyDbfs,
          doaArrayRelativeDeg: rf.doaDeg,
          sensorGeo: bestKnownGeoFor(e.linkKey),
        );
        await send(obs);
        if (e.aiLabel != null && e.aiConfidence != null) {
          final obsId = (obs['event'] as Map)['event_id'] as String;
          await send(zmetaInference(
            platformId: platform,
            observationId: obsId,
            ts: e.timestamp,
            label: e.aiLabel!,
            confidence: e.aiConfidence!,
          ));
        }
        // ML drone-type guess as a second INFERENCE_EVENT beside the
        // disturbance one, labeled as an ML estimate by its model
        // name. A forced-UNKNOWN guess (confidence as low as ~0.25)
        // is not evidence about the target and never leaves the
        // device. The noise flag is NOT emitted: the ZMeta observation
        // schema carries no free-form flag field, and the contract
        // forbids inventing schema — the flag stays a local display.
        if (e.droneType != null &&
            e.droneType != 'UNKNOWN' &&
            e.droneTypeConfidence != null) {
          final obsId = (obs['event'] as Map)['event_id'] as String;
          await send(zmetaInference(
            platformId: platform,
            observationId: obsId,
            ts: e.timestamp,
            label: e.droneType!,
            confidence: e.droneTypeConfidence!,
            modelName: 'outride-drone-type-clf',
          ));
        }
      }
    } catch (_) {}
  }

  /// Honest RF parameters for a link key, or null when they can't be
  /// established (the event is then refused, not fabricated).
  _ZmetaRf? _zmetaRf(String linkKey) {
    final parts = linkKey.split(' → ');
    final driver = driverOf(parts.first);
    switch (driver) {
      case 'silvus':
      case 'sim':
        // His Silvus pair: 2440 MHz, 10 MHz channel.
        return const _ZmetaRf(2440000000, 10000000);
      case 'sdr':
        // Virtual link `sdr:<radio> → sdr:band-<label>`: look up the
        // band the bridge last reported.
        if (parts.length < 2) return null;
        final label = parts[1].startsWith('sdr:band-')
            ? parts[1].substring('sdr:band-'.length)
            : parts[1];
        for (final p in _pollers) {
          final d = p.driver;
          if (d is SdrDriver) {
            for (final b in d.latestBands) {
              if (b.band == label) {
                return _ZmetaRf(
                  b.centerMhz * 1e6,
                  b.bwMhz * 1e6,
                  energyDbfs: b.energyDbfs,
                );
              }
            }
          }
        }
        return null;
      case 'kraken':
        // Virtual link `kraken:doa → kraken:<freq>MHz`.
        if (parts.length < 2) return null;
        final m = RegExp(r'([\d.]+)MHz').firstMatch(parts[1]);
        final mhz = m == null ? null : double.tryParse(m.group(1)!);
        if (mhz == null) return null;
        final h = history[linkKey];
        final doa = (h != null && h.isNotEmpty) ? h.last.bearingDeg : null;
        return _ZmetaRf(mhz * 1e6, 0.0, doaDeg: doa);
      default:
        return null;
    }
  }

  // ---- Radio manager (persisted) ----

  static const _radiosKey = 'rf_sentry_radios_v1';

  Future<void> _loadRadios() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_radiosKey);
      if (raw == null) return;
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      radioConfigs
        ..clear()
        ..addAll(list.map(RadioConfig.fromJson));
    } catch (_) {
    } finally {
      _radiosLoaded = true;
    }
  }

  Future<void> _saveRadios() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _radiosKey,
        jsonEncode([for (final c in radioConfigs) c.toJson()]),
      );
    } catch (_) {}
  }

  // ---- Persisted settings (ZMeta block + CoT block) ----
  // NOTE: the storage key keeps its historical 'zmeta' name — renaming
  // it would orphan every existing install's saved settings.

  static const _zmetaSettingsKey = 'rf_sentry_zmeta_v1';

  Future<void> _loadZmetaSettings() async {
    try {
      // ArcGIS key lives ONLY in secure storage; load it on
      // every boot path (fresh install has no settings JSON
      // yet, but may already hold a stored key).
      settings.arcgisApiKey = await ArcGisKeyStore.load();
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_zmetaSettingsKey);
      if (raw == null) {
        // Fresh install — no stored settings. Resolve the simulated
        // default now (LIVE on real apps; the web sim always runs
        // simulated — except the experimental web build, which is a
        // live-feed client, default LIVE) so the first frame already
        // shows the right pill.
        settings.simulatedMode = resolveSimulatedMode(
          stored: null,
          isWeb: _isWeb,
          isExperimentalBuild: kIsExperimentalBuild,
        );
        // The watcher switch follows the resolved mode from boot (B1).
        _applyWatcherSwitch();
        _settingsLoaded = true;
        return;
      }
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      settings.applyJson(decoded);
      // v0.29.7: a stored operator choice wins on non-web; the web
      // sim always runs simulated, even with a stored false. Read the
      // stored value out of the raw JSON rather than the field, so a
      // missing key is distinguishable from a stored false.
      final storedSim = decoded['simulatedMode'];
      settings.simulatedMode = resolveSimulatedMode(
        stored: storedSim is bool ? storedSim : null,
        isWeb: _isWeb,
        isExperimentalBuild: kIsExperimentalBuild,
      );
    } catch (_) {
      // Corrupt prefs: keep defaults.
    }
    // The persisted trusted-sources list gates BOTH unauthenticated
    // inputs from boot — _configureCot covers CoT; the node UDP hub
    // needs its own call or the 49160 allowlist silently reverts to
    // accept-any on every restart (reviewer catch, 2026-10-21).
    NodeUdpHub.setAllowedSourcesFromText(settings.trustedSources);
    // Same boot rule for the Skydio surfaces: the persisted friendly
    // registry and Remote ID toggle must be live from boot, not only
    // after the next settings save.
    _applySkydioSettings();
    unawaited(_configureCot());
    unawaited(_configureCooperativeFeeds());
    unawaited(_configureAdos());
    // Persisted Mayara enable must start polling at boot like
    // every other feed — without this it only ever started on
    // a settings save / toggle after relaunch.
    _configureMayara();
    // v0.29.3: the web tile loader follows the persisted tile
    // source from boot (USGS only, else USGS Topo).
    // Cloudflare auto-path: one boot evaluation now that the persisted
    // settings are in — if a Cloudflare-mode ingest URL is stored and
    // the hub answers, the transport selects HTTPS by itself.
    // Unawaited with a short probe timeout: boot never waits on it.
    unawaited(evaluateCloudflarePath());
    // ZeroTier auto-connect: one boot evaluation too — if a ZeroTier
    // join is stored and the tunnel is up, the transport selects
    // 'zerotier' by itself.
    unawaited(evaluateZerotierPath());
    // WireGuard tunnel: one boot evaluation too — detection only, so
    // the Tunnels & Feeds row reads UP/DOWN from the first frame.
    unawaited(evaluateWireguardPath());
    // Start the re-check timer from boot (see _startCloudflareRecheckTimer):
    // a hub that comes up later must connect without anyone opening
    // Settings first.
    _startCloudflareRecheckTimer();
    _startZerotierRecheckTimer();
    // The persisted settings are in: re-apply the watcher switch
    // (B1). The load is async, so discovery may already have
    // started on the constructor defaults — this stops the
    // coordinator before its first 5 s tick when the stored setting
    // is OFF or the mode is simulated.
    _applyWatcherSwitch();
    _settingsLoaded = true;
    notifyListeners();
  }

  Future<void> _saveSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _zmetaSettingsKey,
        jsonEncode(settings.toJson()),
      );
    } catch (_) {}
  }

  Future<void> addRadio(RadioConfig c) async {
    // Dispose-safe (S2): a late watcher/announce callback must not
    // add a config — and notify — after AppState is gone.
    if (_disposed) return;
    radioConfigs.add(c);
    await _saveRadios();
    if (polling && !settings.simulatedMode) start();
    _syncHomeConfigs();
    notifyListeners();
  }

  /// Apply the Silvus-USB auto-connect switch (+ live mode) to the
  /// home discovery watchers. The switch must hold from boot, not
  /// only after the first Start: the watcher coordinator defaults
  /// ON, so a stored OFF (or simulated mode) would otherwise be
  /// violated from boot until Start (B1). Applied at construction
  /// (defaults), after the persisted settings load, before discovery
  /// starts, and on every settings save.
  void _applyWatcherSwitch() {
    homeDiscovery.setWatchersEnabled(
      settings.autoConnectSilvusUsb && !settings.simulatedMode,
    );
  }

  /// (Re)start the device auto-connect watchers. Called at the end
  /// of start() and when the auto-connect setting changes. The
  /// coordinator itself lives in [homeDiscovery] now (same Silvus
  /// USB watcher, same 5 s cadence) — this only flips its switch
  /// and refreshes the home list. Watchers never remove configs —
  /// a watcher only ADDS validated devices.
  void _startAutoConnect() {
    _applyWatcherSwitch();
    _syncHomeConfigs();
  }

  /// A validated device appeared. Dedupe by driverId+address (an
  /// interface flap must not clone the config), then add it — addRadio
  /// restarts polling so the new driver starts immediately.
  Future<void> _onAutoConnectCandidate(AutoConnectCandidate c) async {
    // Defense in depth for B1: a candidate whose poll started before
    // the switch flipped off must not add a config after the fact.
    // (The coordinator itself only runs while the switch is on.)
    if (!settings.autoConnectSilvusUsb || settings.simulatedMode) return;
    final known = radioConfigs.any(
      (r) => r.driverId == c.familyId && r.address == c.address,
    );
    if (known) return;
    await addRadio(RadioConfig(
      driverId: c.familyId,
      address: c.address,
      label: c.label,
      pollInterval: settings.pollInterval,
    ));
  }

  /// Auto-connect toggle for Silvus USB. Takes effect immediately.
  Future<void> setAutoConnectSilvusUsb(bool v) async {
    settings.autoConnectSilvusUsb = v;
    await _saveSettings();
    _startAutoConnect();
    notifyListeners();
  }

  // ---- Home page: discovery + connection list ----

  static const _knownDevicesKey = 'rf_sentry_known_devices_v1';

  /// Build the home discovery coordinator and start it from boot.
  /// The web sim has no UDP socket, so it keeps remembered rows
  /// only — its listener never starts. Failure-safe throughout: a
  /// bind failure is recorded on the coordinator, never thrown.
  void _initHomeDiscovery() {
    homeDiscovery = _homeDiscoveryOverride ??
        HomeDiscovery(
          watchers: [
            SilvusUsbWatcher(
              knownAddresses: () => radioConfigs
                  .where((r) => r.driverId == 'silvus')
                  .map((r) => r.address)
                  .toSet(),
              onHandshakeFailure: (ip) {
                if (_disposed) return;
                homeDiscovery.notePlugInReport(PlugInReport(
                  id: 'silvus@$ip',
                  name: 'Silvus radio (USB)',
                  kind: PlugInKind.radio,
                  outcome: PlugInOutcome.cannotConnect,
                  reason:
                      "Can't connect: the USB link is up but the radio did not answer its handshake at $ip.",
                  nextStep:
                      'Check the radio has power and finished booting, then replug the USB cable.',
                  transport: 'USB',
                  familyId: 'silvus',
                  port: 'USB · $ip',
                ));
              },
            ),
          ],
          onCandidate: _onAutoConnectCandidate,
          onAnnounce: _onHomeAnnounce,
          onFetchTraffic: _onHomeFetchTraffic,
          loadKnown: () async {
            final prefs = await SharedPreferences.getInstance();
            return prefs.getString(_knownDevicesKey);
          },
          saveKnown: (raw) async {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(_knownDevicesKey, raw);
          },
        );
    homeDiscovery.addListener(() {
      if (!_disposed) notifyListeners();
    });
    // Apply the switch now, on the settings as they stand (defaults
    // at construction; the persisted load re-applies it below): the
    // watcher coordinator defaults ON, and discovery starts from the
    // app shell before the first Start ever runs (B1).
    _applyWatcherSwitch();
    if (_isWeb) {
      // The web sim has no UDP socket, so it keeps the remembered
      // rows only — store-only start, then the saved configs sync
      // over them. (S1: the old early return skipped both, so the
      // web list was always empty despite the comment above.)
      unawaited(_radiosReady.then((_) async {
        await homeDiscovery.startStoreOnly();
        if (!_disposed) _syncHomeConfigs();
      }));
      return;
    }
    // Discovery is NOT started here. HomeDiscovery owns periodic
    // timers (staleness sweep, watcher polls); starting them in the
    // constructor would leave pending timers in every widget test
    // that pumps an AppState, and flutter_test checks timers before
    // tearDowns run. The app shell starts discovery from its own
    // initState instead (main.dart), and tests start it explicitly.
    // Configs load async; sync once they land so remembered rows
    // promote to config rows instead of doubling up.
    unawaited(_radiosReady.then((_) {
      if (!_disposed) _syncHomeConfigs();
    }));
  }

  /// Starts home-page discovery (passive UDP 49160 listen, USB
  /// watcher, remembered-device revalidation). Called by the app
  /// shell's initState (see main.dart) — not the constructor, so
  /// widget tests pumping an AppState do not inherit its timers.
  /// Idempotent; safe to call more than once.
  void startHomeDiscovery() {
    if (_isWeb) {
      // Store-only: remembered rows, no listener, no watchers.
      unawaited(homeDiscovery.startStoreOnly().then((_) {
        if (!_disposed) _syncHomeConfigs();
      }));
      return;
    }
    // Apply the stored switch before the first watcher poll: the
    // persisted settings load is async, so the constructor-time
    // default (ON) may still be standing here (B1).
    _applyWatcherSwitch();
    unawaited(homeDiscovery.start());
    // Universal plug-in detection: anything plugged in after launch
    // is identified; cameras auto-connect to the list-first camera
    // list, radios/sensors auto-connect where a safe driver exists,
    // otherwise the operator gets a plain reason banner. Read-only
    // OS enumeration; never opens/writes a device.
    _usbPlugInWatcher ??= UsbPlugInWatcher(
      onReport: (r) {
        if (_disposed || settings.simulatedMode) return;
        var report = r;
        if (r.kind == PlugInKind.camera &&
            r.outcome == PlugInOutcome.connecting) {
          // Make the claim real: acquire the shared camera hub so
          // the camera actually lands in the list-first camera
          // list (deactivated until ACTIVATE). Released on dispose.
          if (!_pluginHubAcquired) {
            _pluginHubAcquired = true;
            UniversalCameraHub.acquire();
          }
        }
        if (r.familyId == 'silvus' &&
            r.outcome == PlugInOutcome.connecting &&
            !settings.autoConnectSilvusUsb) {
          report = PlugInReport(
            id: r.id,
            name: r.name,
            kind: r.kind,
            outcome: PlugInOutcome.cannotConnect,
            reason:
                "Can't auto-connect: Silvus USB auto-connect is switched off in Settings.",
            nextStep: 'Turn it on, or add the radio manually in Radios & Networks.',
            transport: r.transport,
            familyId: r.familyId,
            port: r.port,
          );
        }
        homeDiscovery.notePlugInReport(report);
      },
      onRemoved: (ids) {
        if (_disposed) return;
        for (final id in ids) {
          homeDiscovery.notePlugInCleared(id);
        }
      },
    )..start();
  }

  UsbPlugInWatcher? _usbPlugInWatcher;
  bool _pluginHubAcquired = false;

  /// A `sensor_announce` arrived (any kind). The SENSOR BUS is the
  /// ingest path that turns announces and their observations into
  /// fusion input, so add it once when it is missing — exactly the
  /// pair the FETCH add form adds. Never re-enables an operator's
  /// explicit off: a disabled SENSOR BUS stays disabled.
  Future<void> _onHomeAnnounce(GenericAnnounce a) async {
    if (radioConfigs.any((c) => c.driverId == 'sensor')) return;
    await addRadio(RadioConfig(
      driverId: 'sensor',
      address: '',
      label: 'SENSOR BUS',
      pollInterval: settings.pollInterval,
    ));
  }

  /// Fetch/LR20 bridge traffic heard on UDP 49160. The bridge never
  /// announces, so this is the only Fetch signal — answer it by
  /// adding FETCH + SENSOR BUS when missing, the same pair the Add
  /// Radio form adds (dedupe lives in [addFetchBall]), AND by
  /// starting polling when it is not running: plugging the Fetch
  /// in must make it appear by itself, with no START press
  /// (Jeremy, Dec 16 — after an app relaunch the bridge was
  /// sending, the config was enabled, LIVE mode was on, and the
  /// Fetch tab never appeared because nobody had pressed START).
  /// Guards: never in simulated mode, never after an explicit
  /// operator STOP, never when every FETCH config is disabled
  /// (an operator's explicit off stays off).
  Future<void> _onHomeFetchTraffic() async {
    if (_disposed || replaying) return;
    if (!_radiosLoaded || !_settingsLoaded) return;
    if (!radioConfigs.any((c) => c.driverId == 'fetch')) {
      await addFetchBall();
    }
    if (_disposed || replaying || settings.simulatedMode || polling ||
        _operatorStopped) {
      return;
    }
    if (!radioConfigs.any((c) => c.driverId == 'fetch' && c.enabled)) {
      return;
    }
    start();
  }

  /// Push the live config + poller state into the home list. Cheap
  /// and change-gated (see [HomeDiscovery.syncConfigs]) — the
  /// watchdog calls it every second while polling.
  ///
  /// The synced set is the radio configs PLUS any ad-hoc poller
  /// (SIMULATED mesh, replay) that [start]/[startReplay] built
  /// without adding to `radioConfigs` — otherwise the running mesh
  /// itself would be missing from its own home page.
  void _syncHomeConfigs() {
    final configs = [...radioConfigs];
    final indexByKey = <String, int>{
      for (var i = 0; i < radioConfigs.length; i++)
        homeKeyForConfig(radioConfigs, i): i,
    };
    for (final p in _pollers) {
      // A poller built from a radio config shares that config object;
      // an ad-hoc poller (SIMULATED mesh, replay) does not.
      final at = configs.indexWhere((c) => identical(c, p.config));
      final key = at >= 0
          ? homeKeyForConfig(configs, at)
          : '${p.config.driverId}@${p.config.address}';
      if (indexByKey.containsKey(key)) continue;
      configs.add(p.config);
    }
    // Poller status, keyed by home key. Matched by config identity:
    // two FETCH balls share driverId+address, so only the config
    // object tells their pollers apart (B2 — a driverId@address map
    // collapsed both balls onto the second one's status).
    final statusByKey = <String, DriverStatus>{};
    for (final p in _pollers) {
      final at = configs.indexWhere((c) => identical(c, p.config));
      final key = at >= 0
          ? homeKeyForConfig(configs, at)
          : '${p.config.driverId}@${p.config.address}';
      statusByKey[key] = p.status;
    }
    homeDiscovery.syncConfigs(
      configs,
      polling: polling,
      statusByKey: statusByKey,
      configIndexByKey: indexByKey,
    );
  }

  /// The home page's device list: discovered + watched + remembered
  /// + configured devices, merged and ranked by [HomeDiscovery].
  List<HomeDevice> get homeDevices => [
        ...homeDiscovery.devices,
        _aryaosHomeDevice,
        _sparrowHomeDevice,
        _coopFeedHomeDevice(CoopFeed.airspace),
        _coopFeedHomeDevice(CoopFeed.remoteIdSentinel),
        _adosHomeDevice,
        _mayaraHomeDevice,
      ];

  HomeDevice get _sparrowHomeDevice {
    final endpoint =
        '${settings.cotListenMulticastGroup}:${settings.cotListenMulticastPort}';
    final listener = _cotListener;
    final HomeDeviceStatus status;
    final String reason;
    if (!settings.sparrowEnabled) {
      status = HomeDeviceStatus.needsOneTap;
      reason = 'Tap to listen for Sparrow DroneID Remote ID / '
          'DJI tracks as CoT (experimental, corroboration only; '
          'enable TAK multicast output in DroneID settings)';
    } else if (listener?.lastError != null) {
      status = HomeDeviceStatus.unavailable;
      reason = 'Listen failed: ${listener!.lastError}';
    } else if (listener != null &&
        listener.isListening &&
        listener.cooperativeDroneCountFor(CooperativeFeed.sparrow) > 0) {
      status = HomeDeviceStatus.connected;
      final m =
          listener.cooperativeDroneCountFor(CooperativeFeed.sparrow);
      reason = '$m Sparrow track(s) heard on $endpoint';
    } else {
      status = HomeDeviceStatus.discovering;
      reason = 'Listening on $endpoint — no Sparrow tracks yet '
          '(broadcasts only; an RF-silent drone emits none)';
    }
    return HomeDevice(
      key: 'sparrow@$endpoint',
      familyId: 'sparrow',
      address: endpoint,
      displayName: 'Sparrow DroneID',
      role: roleForFamily('sparrow'),
      transport: 'COT MULTICAST',
      port: 'UDP $endpoint',
      status: status,
      reason: reason,
      source: HomeDeviceSource.config,
      tapAction: settings.sparrowEnabled
          ? HomeTapAction.none
          : HomeTapAction.enableSparrow,
    );
  }

  HomeDevice _coopFeedHomeDevice(CoopFeed feed) {
    final enabled = feed == CoopFeed.airspace
        ? settings.airspaceEnabled
        : settings.remoteIdSentinelEnabled;
    final count =
        cooperativeFeedStore.countFor(feed, DateTime.now());
    final hubError = NodeUdpHub.lastError;
    final isAirspace = feed == CoopFeed.airspace;
    return HomeDevice(
      key: '${feed.wire}@udp49160',
      familyId: feed.wire,
      address: 'UDP 49160',
      displayName: isAirspace
          ? 'AIRSPACE Remote ID dongle'
          : 'Remote ID sentinel',
      role: roleForFamily(feed.wire),
      transport: 'UDP BRIDGE',
      port: 'UDP 49160',
      status: !enabled
          ? HomeDeviceStatus.needsOneTap
          : hubError != null
              ? HomeDeviceStatus.unavailable
              : count > 0
                  ? HomeDeviceStatus.connected
                  : HomeDeviceStatus.discovering,
      reason: !enabled
          ? (isAirspace
              ? 'Tap to listen for the AIRSPACE serial bridge '
                  '(experimental, corroboration only)'
              : 'Tap to listen for the remoteid-sentinel sidecar '
                  'bridge + advisory spoof grading (experimental)')
          : hubError != null
              ? 'UDP 49160 listen failed: $hubError'
              : count > 0
                  ? '$count cooperative track(s) heard on UDP 49160'
              : 'Listening on UDP 49160 — no bridge tracks yet '
                  '(broadcasts only; an RF-silent drone emits none)',
      source: HomeDeviceSource.config,
      tapAction: enabled
          ? HomeTapAction.none
          : isAirspace
              ? HomeTapAction.enableAirspace
              : HomeTapAction.enableRemoteIdSentinel,
    );
  }

  HomeDevice get _adosHomeDevice {
    final host = settings.adosHost.trim();
    final endpoint = host.isEmpty
        ? 'no address set'
        : 'http://${host.contains(':') ? host : '$host:8080'}';
    final feed = _adosFeed;
    return HomeDevice(
      key: 'ados@$endpoint',
      familyId: 'ados',
      address: endpoint,
      displayName: 'Altnautica ADOS',
      role: roleForFamily('ados'),
      transport: 'HTTP POLL (RX-ONLY)',
      port: endpoint,
      status: !settings.adosEnabled
          ? HomeDeviceStatus.needsOneTap
          : feed?.lastError != null
              ? HomeDeviceStatus.unavailable
              : feed?.lastOkAt != null
                  ? HomeDeviceStatus.connected
                  : HomeDeviceStatus.discovering,
      reason: !settings.adosEnabled
          ? 'Tap to poll ADOS telemetry + vision, GET-only '
              '(experimental, corroboration only; set host + '
              'pairing key in Settings)'
          : feed?.statusLine ?? 'ADOS starting',
      source: HomeDeviceSource.config,
      tapAction: settings.adosEnabled
          ? HomeTapAction.none
          : HomeTapAction.enableAdos,
    );
  }

  HomeDevice get _mayaraHomeDevice {
    final host = MayaraFeed.sanitizeHost(settings.mayaraHost);
    final endpoint = settings.simulatedMode
        ? 'SIMULATED (no radar)'
        : MayaraFeed.endpointLabelFor(host);
    final feed = _mayaraFeed;
    // Enabled but no address (and not simulated): that is an
    // operator-action state, not "discovering" — the row must
    // say no address set, matching the endpoint label.
    final enabledNoHost =
        settings.mayaraEnabled && !settings.simulatedMode && host.isEmpty;
    return HomeDevice(
      key: 'mayara@$endpoint',
      familyId: 'mayara',
      address: endpoint,
      displayName: 'Mayara marine radar',
      role: roleForFamily('mayara'),
      transport: 'HTTP POLL (RX-ONLY)',
      port: endpoint,
      status: !settings.mayaraEnabled || enabledNoHost
          ? HomeDeviceStatus.needsOneTap
          : feed?.lastError != null
              ? HomeDeviceStatus.unavailable
              : feed?.lastOkAt != null
                  ? HomeDeviceStatus.connected
                  : HomeDeviceStatus.discovering,
      reason: !settings.mayaraEnabled
          ? 'Tap to poll Mayara ARPA radar targets, GET-only '
              '(experimental, corroboration only; set host in '
              'Settings; needs mayara-server + a marine radar)'
          : enabledNoHost
              ? 'Mayara enabled but no address set — set the '
                  'host in Settings'
              : feed?.statusLine ?? 'Mayara starting',
      source: HomeDeviceSource.config,
      tapAction: settings.mayaraEnabled
          ? HomeTapAction.none
          : HomeTapAction.enableMayara,
    );
  }

  /// AryaOS cooperative-track row (EXPERIMENTAL): always present
  /// in DEVICES so the gateway is discoverable; one tap starts
  /// listening. Real endpoint only — the configured CoT listen
  /// group/port, never an invented address.
  HomeDevice get _aryaosHomeDevice {
    final endpoint =
        '${settings.cotListenMulticastGroup}:${settings.cotListenMulticastPort}';
    final listener = _cotListener;
    final HomeDeviceStatus status;
    final String reason;
    if (!settings.aryaosEnabled) {
      status = HomeDeviceStatus.needsOneTap;
      reason = 'Tap to listen for ADS-B / AIS / Remote ID / '
          'DroneID tracks from an AryaOS gateway (experimental, '
          'corroboration only)';
    } else if (listener?.lastError != null) {
      status = HomeDeviceStatus.unavailable;
      reason = 'Listen failed: ${listener!.lastError}';
    } else if (listener != null &&
        listener.isListening &&
        listener.cooperativeCount > 0) {
      status = HomeDeviceStatus.connected;
      final m = listener.cooperativeCount;
      reason = '$m cooperative track${m == 1 ? '' : 's'} heard '
          'on $endpoint';
    } else if (listener == null || !listener.isListening) {
      status = HomeDeviceStatus.discovering;
      reason = 'Socket not started yet — endpoint $endpoint';
    } else {
      status = HomeDeviceStatus.discovering;
      reason = 'Listening on $endpoint — no cooperative tracks '
          'yet (broadcasts only; an RF-silent drone emits none)';
    }
    return HomeDevice(
      key: 'aryaos@$endpoint',
      familyId: 'aryaos',
      address: endpoint,
      displayName: 'AryaOS gateway',
      role: roleForFamily('aryaos'),
      transport: 'COT MULTICAST',
      port: 'UDP $endpoint',
      status: status,
      reason: reason,
      source: HomeDeviceSource.config,
      tapAction: settings.aryaosEnabled
          ? HomeTapAction.none
          : HomeTapAction.enableAryaos,
    );
  }

  /// BLE advertisers from the last scan ([wifi.ble]). Bluetooth is
  /// scan-only in this app — there is no persistent BLE connection
  /// — so rows read SEEN, never CONNECTED, and the list always
  /// offers a one-tap scan first.
  List<HomeDevice> get homeBleDevices {
    final ble = wifi.ble;
    if (ble.devices.isNotEmpty) {
      return [
        for (final d in ble.devices)
          HomeDevice(
            key: 'ble@${d.id}',
            familyId: 'ble',
            address: d.id,
            displayName: d.name.isEmpty ? '(unnamed)' : d.name,
            role: roleForFamily('ble'),
            transport: 'BLE',
            port: 'BLE ${d.id}',
            status: HomeDeviceStatus.seen,
            reason:
                'Heard advertising — ${d.rssiDbm.toStringAsFixed(0)} dBm, never paired',
            lastSeen: d.lastSeen,
            source: HomeDeviceSource.ble,
          ),
      ];
    }
    if (ble.scanning) {
      return [
        HomeDevice(
          key: 'ble@scanning',
          familyId: 'ble',
          address: '',
          displayName: 'BLUETOOTH',
          role: roleForFamily('ble'),
          transport: 'BLE',
          port: 'BLE',
          status: HomeDeviceStatus.discovering,
          reason: 'Scanning for Bluetooth advertisers…',
          source: HomeDeviceSource.ble,
        ),
      ];
    }
    if (ble.scannedAt != null) {
      return [
        HomeDevice(
          key: 'ble@none',
          familyId: 'ble',
          address: '',
          displayName: 'BLUETOOTH',
          role: roleForFamily('ble'),
          transport: 'BLE',
          port: 'BLE',
          status: HomeDeviceStatus.needsOneTap,
          reason: 'Nothing advertising nearby — tap to scan again',
          tapAction: HomeTapAction.scanBle,
          source: HomeDeviceSource.ble,
        ),
      ];
    }
    return [
      HomeDevice(
        key: 'ble@tap',
        familyId: 'ble',
        address: '',
        displayName: 'BLUETOOTH',
        role: roleForFamily('ble'),
        transport: 'BLE',
        port: 'BLE',
        status: HomeDeviceStatus.needsOneTap,
        reason: 'Bluetooth only advertises when scanned — one tap, no pairing',
        tapAction: HomeTapAction.scanBle,
        source: HomeDeviceSource.ble,
      ),
    ];
  }

  /// Wi-Fi access points the phone sees ([wifi.readings]). The list
  /// is SEEN, never CONNECTED — these are the links the on-device
  /// Wi-Fi sensor watches. Capped at 12, connected AP first, then
  /// strongest signal.
  List<HomeDevice> get homeWifiDevices {
    if (!wifiVisionEnabled) {
      return [
        HomeDevice(
          key: 'wifi@off',
          familyId: 'wifi',
          address: '',
          displayName: 'WI-FI SENSING',
          role: 'WI-FI ACCESS POINTS (IN VIEW)',
          transport: 'WI-FI',
          port: 'ON-DEVICE',
          status: HomeDeviceStatus.needsOneTap,
          reason: 'Wi-Fi sensing is off — tap to start watching nearby access points',
          tapAction: HomeTapAction.startWifiSensing,
          source: HomeDeviceSource.wifi,
        ),
      ];
    }
    final readings = wifi.readings;
    if (readings.isEmpty) {
      return [
        HomeDevice(
          key: 'wifi@listening',
          familyId: 'wifi',
          address: '',
          displayName: 'WI-FI SENSING',
          role: 'WI-FI ACCESS POINTS (IN VIEW)',
          transport: 'WI-FI',
          port: 'ON-DEVICE',
          status: HomeDeviceStatus.discovering,
          reason: 'Listening for nearby access points…',
          source: HomeDeviceSource.wifi,
        ),
      ];
    }
    final sorted = [...readings]..sort((a, b) {
        if (a.isConnected != b.isConnected) return a.isConnected ? -1 : 1;
        return b.rssiDbm.compareTo(a.rssiDbm);
      });
    return [
      for (final r in sorted.take(12))
        HomeDevice(
          key: 'wifi@${r.bssid}',
          familyId: 'wifi',
          address: r.bssid,
          displayName: r.ssid.isEmpty ? '(hidden network)' : r.ssid,
          role: 'WI-FI ACCESS POINT (IN VIEW)',
          transport: 'WI-FI',
          port: 'ON-DEVICE · ${r.bssid}',
          status: HomeDeviceStatus.seen,
          reason: r.isConnected
              ? 'Connected to this access point'
              : 'In view — ${r.rssiDbm.toStringAsFixed(0)} dBm',
          source: HomeDeviceSource.wifi,
        ),
    ];
  }

  /// Tunnel / transport rows. Only rows with something real to say
  /// appear: a join that is stored, a probe that has run, an ingest
  /// URL that is set. Transport detail still lives on Tunnels &
  /// Feeds — this is the at-a-glance list, not a second copy.
  List<HomeDevice> get homeTransportDevices {
    final out = <HomeDevice>[];
    final hasZtJoin = settings.zerotierNetworkId.trim().isNotEmpty ||
        settings.zmetaTargetZt.trim().isNotEmpty;
    if (hasZtJoin) {
      final (status, reason) = zerotierPathActive
          ? (HomeDeviceStatus.connected, 'Tunnel up — ZMeta transport')
          : zerotierTunnelDetected && zerotierPathReason == 'wireguard'
              ? (
                  HomeDeviceStatus.connected,
                  'Tunnel up — WireGuard owns the transport'
                )
              : zerotierTunnelDetected
                  ? (
                      HomeDeviceStatus.unavailable,
                      zerotierPathReason == 'not configured'
                          ? 'Tunnel up — no ZMeta target set'
                          : 'Tunnel $zerotierPathReason',
                    )
                  : (
                      HomeDeviceStatus.unavailable,
                      'Tunnel $zerotierPathReason',
                    );
      out.add(HomeDevice(
        key: 'transport@zerotier',
        familyId: 'zerotier',
        address: settings.zerotierIp.isNotEmpty
            ? settings.zerotierIp
            : settings.zmetaTargetZt,
        displayName: 'ZEROTIER',
        role: 'TUNNEL (ZMETA TRANSPORT)',
        transport: 'ZEROTIER',
        port: settings.zerotierIp.isNotEmpty
            ? 'ZT ${settings.zerotierIp}'
            : 'ZEROTIER',
        status: status,
        reason: reason,
        source: HomeDeviceSource.transport,
      ));
    }
    if (wireguardTunnelDetected != null) {
      final detected = wireguardTunnelDetected!;
      out.add(HomeDevice(
        key: 'transport@wireguard',
        familyId: 'wireguard',
        address: wireguardDetectedAddress ?? '',
        displayName: 'WIREGUARD',
        role: 'TUNNEL (ZMETA TRANSPORT)',
        transport: 'WIREGUARD',
        port: wireguardDetectedAddress ?? 'WIREGUARD',
        status:
            detected ? HomeDeviceStatus.connected : HomeDeviceStatus.unavailable,
        reason: detected ? 'Tunnel up' : 'No WireGuard tunnel seen',
        source: HomeDeviceSource.transport,
      ));
    }
    if (settings.zmetaIngestUrl.trim().isNotEmpty) {
      out.add(HomeDevice(
        key: 'transport@cloudflare',
        familyId: 'cloudflare',
        address: settings.zmetaIngestUrl,
        displayName: 'CLOUDFLARE (HTTPS)',
        role: 'INGEST (ZMETA TRANSPORT)',
        transport: 'HTTPS',
        status: cloudflarePathActive
            ? HomeDeviceStatus.connected
            : HomeDeviceStatus.unavailable,
        reason:
            cloudflarePathActive ? 'HTTPS ingest live' : cloudflarePathReason,
        source: HomeDeviceSource.transport,
      ));
    }
    if (tailscaleTunnelDetected != null) {
      final detected = tailscaleTunnelDetected!;
      out.add(HomeDevice(
        key: 'transport@tailscale',
        familyId: 'tailscale',
        address: tailscaleDetectedAddress ?? '',
        displayName: 'TAILSCALE',
        role: 'TUNNEL',
        transport: 'TAILSCALE',
        port: tailscaleDetectedAddress ?? 'TAILSCALE',
        status:
            detected ? HomeDeviceStatus.connected : HomeDeviceStatus.unavailable,
        reason: detected ? 'Tunnel up' : 'No Tailscale tunnel seen',
        source: HomeDeviceSource.transport,
      ));
    }
    return out;
  }

  /// One-tap Fetch add (home page + Radios & Networks form share
  /// this): a FETCH config every call, SENSOR BUS once. A second
  /// call is a second ball — the LR20 branch's tested semantics
  /// (lr20_fetch_wiring_test: adding FETCH twice gives fetch 2,
  /// sensor 1); the bus is shared and must never clone. Returns
  /// what was added so callers can say so. Never re-enables an
  /// operator's explicit off: a disabled SENSOR BUS stays disabled.
  Future<({bool fetchAdded, bool sensorAdded})> addFetchBall() async {
    await addRadio(RadioConfig(
      driverId: 'fetch',
      address: '',
      label: 'FETCH BALL',
      pollInterval: settings.pollInterval,
    ));
    var sensorAdded = false;
    if (!radioConfigs.any((c) => c.driverId == 'sensor')) {
      await addRadio(RadioConfig(
        driverId: 'sensor',
        address: '',
        label: 'SENSOR BUS',
        pollInterval: settings.pollInterval,
      ));
      sensorAdded = true;
    }
    return (fetchAdded: true, sensorAdded: sensorAdded);
  }

  /// One-tap LAN scan from the home page. Same scan the Radios &
  /// Networks screen runs ([scan]); hits land in the home list as
  /// NEEDS A TAP rows — a scan hit is a candidate, never auto-added.
  /// Never runs on launch.
  Future<void> scanNetworkForHome() async {
    if (homeScanning) return;
    homeScanning = true;
    homeScanError = null;
    notifyListeners();
    try {
      final found = await scan();
      for (final r in found) {
        homeDiscovery.noteScanResult(
          familyId: r.driverId,
          address: r.ip,
          label: r.label,
        );
      }
      if (found.isEmpty) {
        homeScanError = 'No radios found on ${settings.subnet}.';
      }
    } catch (e) {
      homeScanError = 'Scan failed: $e';
    } finally {
      homeScanning = false;
      notifyListeners();
    }
  }

  /// One-tap Bluetooth scan from the home page. Results land in
  /// [homeBleDevices] as SEEN rows; Bluetooth is scan-only, never
  /// paired, never connected. Fails soft (Bluetooth off/absent).
  Future<void> scanBle() async {
    notifyListeners();
    try {
      await wifi.ble.scan(simulate: settings.simulatedMode);
    } catch (_) {}
    notifyListeners();
  }

  /// One-tap Tailscale check from the home page. The probe is
  /// on-demand (mirroring the Tunnels & Feeds detail screen);
  /// a probe failure leaves the previous state alone.
  Future<void> checkTailscale() async {
    try {
      final up = await tailscaleTunnelUp();
      tailscaleTunnelDetected = up;
      tailscaleDetectedAddress =
          up == true ? await tailscaleLocalAddress() : null;
    } catch (_) {}
    notifyListeners();
  }

  /// Re-check every tunnel/transport now (home page action).
  Future<void> checkTunnels() async {
    await checkTailscale();
    await evaluateZerotierPath();
    await evaluateWireguardPath();
    await evaluateCloudflarePath();
  }

  /// Run one home row's tap action. The home page never sends the
  /// operator to Settings for gear that is already known.
  Future<void> handleHomeTap(HomeDevice d) async {
    switch (d.tapAction) {
      case HomeTapAction.none:
        return;
      case HomeTapAction.addFetchBall:
        await addFetchBall();
      case HomeTapAction.scanNetwork:
        await scanNetworkForHome();
      case HomeTapAction.scanBle:
        await scanBle();
      case HomeTapAction.startWifiSensing:
        toggleWifiVision(true);
      case HomeTapAction.checkTailscale:
        await checkTailscale();
      case HomeTapAction.addRadio:
        if (d.familyId == 'fetch') {
          await addFetchBall();
          return;
        }
        await addRadio(RadioConfig(
          driverId: d.familyId,
          address: d.address,
          pollInterval: settings.pollInterval,
        ));
      case HomeTapAction.enableRadio:
        final i = d.configIndex;
        if (i != null) await setRadioEnabled(i, true);
      case HomeTapAction.enableAryaos:
        await setAryaosEnabled(true);
      case HomeTapAction.enableSparrow:
        await setSparrowEnabled(true);
      case HomeTapAction.enableAirspace:
        await setAirspaceEnabled(true);
      case HomeTapAction.enableRemoteIdSentinel:
        await setRemoteIdSentinelEnabled(true);
      case HomeTapAction.enableAdos:
        await setAdosEnabled(true);
      case HomeTapAction.enableMayara:
        await setMayaraEnabled(true);
    }
  }

  /// Dashboard radios card: TAK/CoT emit link state. Multicast is
  /// connectionless by design, so it reports the mode, not a link.
  String get cotLinkStatus {
    if (!settings.cotEmitEnabled) return 'OFF';
    if (settings.cotEmitUseMulticast) return 'MULTICAST';
    final p = _cotPublisher;
    if (p == null) return 'OFF';
    if (p.takConnected) return 'LINKED';
    return 'RETRYING';
  }

  Future<void> removeRadioAt(int i) async {
    if (i < 0 || i >= radioConfigs.length) return;
    // Removing the FETCH driver retires its session: the throw
    // point goes with it (see stop() — same rule, for the case
    // where the driver was configured but never started polling).
    if (radioConfigs[i].driverId == 'fetch') {
      throwPoint = null;
      throwPointError = null;
    }
    radioConfigs.removeAt(i);
    await _saveRadios();
    if (polling && !settings.simulatedMode) start();
    _syncHomeConfigs();
    notifyListeners();
  }

  Future<void> setRadioEnabled(int i, bool on) async {
    if (i < 0 || i >= radioConfigs.length) return;
    radioConfigs[i].enabled = on;
    await _saveRadios();
    if (polling && !settings.simulatedMode) start();
    _syncHomeConfigs();
    notifyListeners();
  }
  Future<List<DiscoveredRadio>> scan() =>
      RadioDiscovery.scanSubnet(settings.subnet);

  /// Persist a new discovery subnet without restarting polling (the
  /// Radios & Networks screen owns this field now that the Radios
  /// section moved out of Settings). Callers persist only after a
  /// scan proves the CIDR parses — a bad subnet never lands here.
  /// Defense in depth: an unparseable CIDR is ignored here too, so
  /// the stored subnet can never become unscannable.
  Future<void> setDiscoverySubnet(String cidr) async {
    if (!RadioDiscovery.isValidCidr(cidr)) return;
    settings.subnet = cidr;
    await _saveSettings();
    notifyListeners();
  }

  // ---- Node layout & defended point (persisted) ----

  static const _prefsKey = 'rf_sentry_layout_v1';

  /// Auto-place newly seen live nodes on a golden-angle spiral so any
  /// node count gets a sane, non-overlapping starting layout. The user
  /// then drags nodes to their real positions on the tracking map.
  void _ensureNodes(List<LinkSample> samples) {
    var changed = false;
    for (final s in samples) {
      for (final id in [s.fromNode, s.toNode]) {
        // Spectrum "nodes" (sdr:rtlsdr0 / sdr:band-433) are not places in
        // the field; they must not appear on the map or in the layout.
        if (driverOf(id) == 'sdr') continue;
        if (!nodePositions.containsKey(id)) {
          final i = nodePositions.length;
          final r = 25.0 + 6.0 * i;
          final a = i * 2.399963; // golden angle
          nodePositions[id] = NodePosition(
            nodeId: id,
            x: r * math.cos(a),
            y: r * math.sin(a),
          );
          changed = true;
        }
      }
    }
    if (changed) {
      _saveLayout();
      notifyListeners();
    }
  }

  /// Place mesh nodes from their GPS positions. The driver reports
  /// lat/lon per node; here they become field-local x/y so the tracking
  /// map and the position solver see real geometry. Nodes the user has
  /// already dragged keep their manual position — GPS only fills in
  /// nodes that were auto-placed.
  void _applyMeshPositions(Map<String, ({double lat, double lon})> pos) {
    if (pos.isEmpty) return;
    // Origin: the persisted GPS origin if the user captured one,
    // otherwise the first mesh node with a fix.
    double? lat0 = gpsOrigin?.lat;
    double? lon0 = gpsOrigin?.lon;
    lat0 ??= pos.values.first.lat;
    lon0 ??= pos.values.first.lon;
    var changed = false;
    for (final e in pos.entries) {
      final n = nodePositions[e.key];
      if (n == null) continue; // _ensureNodes creates it next poll
      n.lat = e.value.lat;
      n.lon = e.value.lon;
      if (!n.userPlaced) {
        final m = latLonToMeters(e.value.lat, e.value.lon, lat0, lon0);
        n.x = m.x;
        n.y = m.y;
        changed = true;
      }
    }
    if (changed) {
      _saveLayout();
      notifyListeners();
    }
  }

  void moveNode(String id, double x, double y) {
    final n = nodePositions[id];
    if (n == null) return;
    n.x = x;
    n.y = y;
    n.userPlaced = true;
    _saveLayout();
    notifyListeners();
  }

  void setNodeHeight(String id, double h) {
    final n = nodePositions[id];
    if (n == null) return;
    n.height = h.clamp(0.0, 500.0);
    _saveLayout();
    notifyListeners();
  }

  /// 'whip' or 'panel' — drives the idealized lobe in the 3D beam view.
  void setNodeAntenna(String id, String antenna) {
    final n = nodePositions[id];
    if (n == null) return;
    n.antenna = antenna == 'panel' ? 'panel' : 'whip';
    _saveLayout();
    notifyListeners();
  }

  /// Callsign validation: 1-16 chars, A-Z 0-9 dash/underscore/space.
  /// Returns the cleaned callsign, or null if invalid.
  static String? cleanCallsign(String raw) {
    final c = raw.trim().toUpperCase();
    if (c.isEmpty || c.length > 16) return null;
    if (!RegExp(r'^[A-Z0-9 _-]+$').hasMatch(c)) return null;
    return c;
  }

  /// Operator-set callsign for a node. Empty string clears it (falls
  /// back to a beacon callsign, then the hardware id). Persists.
  /// Returns false when the callsign is invalid.
  bool setNodeCallsign(String id, String raw) {
    final n = nodePositions[id];
    if (n == null) return false;
    final c = raw.trim();
    if (c.isEmpty) {
      n.callsign = null;
      n.callsignByUser = false;
    } else {
      final clean = cleanCallsign(c);
      if (clean == null) return false;
      n.callsign = clean;
      n.callsignByUser = true;
    }
    _saveLayout();
    notifyListeners();
    return true;
  }

  /// Beacon-broadcast callsigns (ESP32 status page). Never overwrite a
  /// user-set callsign.
  void _applyBeaconCallsigns(Map<String, String> beaconCallsigns) {
    var changed = false;
    for (final e in beaconCallsigns.entries) {
      final n = nodePositions[e.key];
      if (n == null || n.callsignByUser) continue;
      final clean = cleanCallsign(e.value);
      if (clean == null) continue;
      if (n.callsign != clean) {
        n.callsign = clean;
        changed = true;
      }
    }
    if (changed) {
      _saveLayout();
      notifyListeners();
    }
  }

  void moveDefended(double x, double y) {
    defended.x = x;
    defended.y = y;
    _saveLayout();
    notifyListeners();
  }

  void resetLayout() {
    nodePositions.clear();
    defended = DefendedPoint(x: 0, y: 0);
    _saveLayout();
    notifyListeners();
  }

  // ---- GPS positioning (persisted origin + per-node capture) ----

  static const _originKey = 'rf_sentry_gps_origin_v1';

  /// WGS84 origin all field-local meters are relative to. Null until set.
  GpsOrigin? gpsOrigin;

  /// True while a GPS fix is being acquired.
  bool gpsBusy = false;

  /// Last GPS status/result line for the UI. Null when nothing to report.
  String? gpsMessage;

  Future<void> _loadGpsOrigin() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_originKey);
      if (raw == null) return;
      gpsOrigin =
          GpsOrigin.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _saveGpsOrigin() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final o = gpsOrigin;
      if (o == null) {
        await prefs.remove(_originKey);
      } else {
        await prefs.setString(_originKey, jsonEncode(o.toJson()));
      }
    } catch (_) {}
  }

  String _accuracyNote(double accuracyM) {
    final acc = '±${accuracyM.toStringAsFixed(0)} M';
    if (accuracyM > 15) {
      return '$acc — COARSE FIX. FOR METER-LEVEL PLACEMENT, CAPTURE FROM THE ANDROID PHONE AT THE NODE.';
    }
    return acc;
  }

  /// Set the field origin to the device's current GPS position.
  Future<void> setGpsOriginHere() async {
    gpsBusy = true;
    gpsMessage = 'ACQUIRING GPS FIX…';
    notifyListeners();
    try {
      final fix = await GpsPositioning.currentFix();
      gpsOrigin = GpsOrigin(lat: fix.lat, lon: fix.lon);
      await _saveGpsOrigin();
      _lastPhoneFix = (
        lat: fix.lat,
        lon: fix.lon,
        altM: fix.altitudeM,
        accuracyM: fix.accuracyM,
        at: DateTime.now(),
      );
      gpsMessage = 'ORIGIN SET — ${_accuracyNote(fix.accuracyM)}';
    } on GpsException catch (e) {
      gpsMessage = e.message;
    } catch (e) {
      gpsMessage = 'GPS ERROR: $e';
    } finally {
      gpsBusy = false;
      notifyListeners();
    }
  }

  /// Walk to the node, tap capture: the node's X/Y is set from the GPS
  /// fix, meters east/north of the origin. The first capture also sets
  /// the origin (node lands at 0,0).
  Future<void> captureNodeGps(String nodeId) async {
    final n = nodePositions[nodeId];
    if (n == null) return;
    gpsBusy = true;
    gpsMessage = 'ACQUIRING GPS FIX FOR $nodeId…';
    notifyListeners();
    try {
      final fix = await GpsPositioning.currentFix();
      var origin = gpsOrigin;
      var originWasSet = false;
      if (origin == null) {
        origin = GpsOrigin(lat: fix.lat, lon: fix.lon);
        gpsOrigin = origin;
        await _saveGpsOrigin();
        originWasSet = true;
      }
      final m = latLonToMeters(fix.lat, fix.lon, origin.lat, origin.lon);
      n.x = m.x;
      n.y = m.y;
      n.lat = fix.lat;
      n.lon = fix.lon;
      n.userPlaced = true;
      _saveLayout();
      _lastPhoneFix = (
        lat: fix.lat,
        lon: fix.lon,
        altM: fix.altitudeM,
        accuracyM: fix.accuracyM,
        at: DateTime.now(),
      );
      final placed =
          '${m.x.toStringAsFixed(1)}, ${m.y.toStringAsFixed(1)} M';
      gpsMessage = originWasSet
          ? 'ORIGIN SET HERE — $nodeId AT 0,0 — ${_accuracyNote(fix.accuracyM)}'
          : '$nodeId PLACED AT $placed — ${_accuracyNote(fix.accuracyM)}';
    } on GpsException catch (e) {
      gpsMessage = e.message;
    } catch (e) {
      gpsMessage = 'GPS ERROR: $e';
    } finally {
      gpsBusy = false;
      notifyListeners();
    }
  }

  /// Place the defended point at the device's current GPS position.
  Future<void> captureDefendedGps() async {
    gpsBusy = true;
    gpsMessage = 'ACQUIRING GPS FIX FOR DEFENDED POINT…';
    notifyListeners();
    try {
      final fix = await GpsPositioning.currentFix();
      var origin = gpsOrigin;
      if (origin == null) {
        origin = GpsOrigin(lat: fix.lat, lon: fix.lon);
        gpsOrigin = origin;
        await _saveGpsOrigin();
      }
      final m = latLonToMeters(fix.lat, fix.lon, origin.lat, origin.lon);
      defended.x = m.x;
      defended.y = m.y;
      _saveLayout();
      _lastPhoneFix = (
        lat: fix.lat,
        lon: fix.lon,
        altM: fix.altitudeM,
        accuracyM: fix.accuracyM,
        at: DateTime.now(),
      );
      gpsMessage =
          'DEFENDED POINT PLACED AT ${m.x.toStringAsFixed(1)}, ${m.y.toStringAsFixed(1)} M — ${_accuracyNote(fix.accuracyM)}';
    } on GpsException catch (e) {
      gpsMessage = e.message;
    } catch (e) {
      gpsMessage = 'GPS ERROR: $e';
    } finally {
      gpsBusy = false;
      notifyListeners();
    }
  }

  Future<void> _loadLayout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      nodePositions.clear();
      for (final n in (j['nodes'] as List).cast<Map<String, dynamic>>()) {
        var p = NodePosition.fromJson(n);
        // v0.11 migration: node IDs are now driver-namespaced
        // (`silvus:90550`). Legacy entries predate namespaces.
        if (!p.nodeId.contains(':')) {
          p = NodePosition(
            nodeId: 'silvus:${p.nodeId}',
            x: p.x,
            y: p.y,
            height: p.height,
            antenna: p.antenna,
            lat: p.lat,
            lon: p.lon,
          );
        }
        nodePositions[p.nodeId] = p;
      }
      defended =
          DefendedPoint.fromJson(j['defended'] as Map<String, dynamic>);
      notifyListeners();
    } catch (_) {
      // Corrupt prefs: start with a fresh layout.
    }
  }

  Future<void> _saveLayout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode({
          'nodes': [
            for (final n in nodePositions.values) n.toJson()
          ],
          'defended': defended.toJson(),
        }),
      );
    } catch (_) {}
  }

  @override
  void dispose() {
    // Idempotent: widget tests dispose at the end of the test body
    // (the binding's timer check runs before tearDowns), with the
    // tearDown dispose as backup — a second call must be a no-op,
    // not a double-dispose of the owned coordinators.
    if (_disposed) return;
    _disposed = true;
    _notifyTrailScheduled = false;
    _watchdog?.cancel();
    _watchdog = null;
    // v0.28.0 live GPS: cancel the pose-provider subscriptions and
    // close its live-stream controllers with the app state.
    unawaited(_liveGpsFixSub?.cancel());
    unawaited(_liveGpsStateSub?.cancel());
    unawaited(_operatorPose.disposeLive());
    // v0.28.0 tile packs: close any open pack databases.
    // v0.29.3 web tiles: drop the loader's listeners.
    // Review fix: these periodic timers were never cancelled on
    // dispose and kept firing (phone-fix refresh, heartbeat, and the
    // Remote ID Wi-Fi poll) against a disposed AppState.
    _zmetaFixTimer?.cancel();
    _zmetaFixTimer = null;
    _zmetaHeartbeatTimer?.cancel();
    _zmetaHeartbeatTimer = null;
    _cloudflareRecheckTimer?.cancel();
    _cloudflareRecheckTimer = null;
    _zerotierRecheckTimer?.cancel();
    _zerotierRecheckTimer = null;
    remoteId.dispose();
    unawaited(_voiceService?.dispose());
    _voiceService = null;
    _usbPlugInWatcher?.stop();
    if (_pluginHubAcquired) UniversalCameraHub.release();
    homeDiscovery.dispose();
    _zmeta?.close();
    _zmeta = null;
    _cotPublisher?.dispose();
    _cotPublisher = null;
    cooperativeFeed.dispose();
    _adosFeed?.stop();
    _adosFeed = null;
    _mayaraFeed?.stop();
    _mayaraFeed = null;
    unawaited(_cotListener?.stop());
    _cotListener = null;
    unawaited(_fleetService?.stop());
    _fleetService = null;
    _fleetChatService?.dispose();
    _fleetChatService = null;
    for (final p in _pollers) {
      p.timer?.cancel();
      try {
        p.driver.dispose();
      } catch (_) {}
    }
    _pollers.clear();
    wifi.stop();
    // v0.26.0: a running Hunt session owns a motion-sensor
    // subscription; close it with the app state, not on next launch.
    unawaited(endHuntSession());
    try {
      _cameraDriver.dispose();
    } catch (_) {}
    super.dispose();
  }
}

/// One driver's poll loop state.
/// Honest RF parameters for one link, resolved for ZMeta export.
class _ZmetaRf {
  const _ZmetaRf(this.freqHz, this.bwHz, {this.doaDeg, this.energyDbfs});
  final double freqHz;
  final double bwHz;
  final double? doaDeg;
  final double? energyDbfs;
}

/// VOXL node status, derived from live data only (never a
/// placeholder) — same rule as every Sensors grid card.
enum VoxlNodeStatus {
  /// DETECT / POSE / STATUS / announce within 30 s.
  connected,

  /// Announced, but nothing fresh in 30 s.
  standby,

  /// Never announced.
  off,
}

/// Live state for one VOXL node (voxl_integration_spec.md §7.5):
/// last announce + latest pose + latest status + last DETECT time +
/// detection count. POSE updates the node's field position for
/// corroboration geometry (see AppState `_voxlDetectGeometry`).
class VoxlNodeState {
  VoxlNodeState({required this.sensorId});

  final String sensorId;

  /// Last registration announce from the bridge, if any.
  VoxlAnnounceObservation? lastAnnounce;

  /// Latest VIO pose (any state — usability is checked by the
  /// consumer via [usablePoseAt]).
  VoxlPoseObservation? latestPose;

  /// Latest bridge status heartbeat, if any.
  VoxlStatusObservation? latestStatus;

  /// Timestamp of the most recent DETECT from this node, if any.
  DateTime? lastDetectAt;

  /// Total DETECTs received from this node this session.
  int detectionCount = 0;

  /// Most recent activity of any kind (announce / pose / status /
  /// DETECT), or null when the node has never been heard from.
  DateTime? get lastSeenAt {
    DateTime? best;
    for (final t in [
      lastAnnounce?.timestamp,
      latestPose?.timestamp,
      latestStatus?.timestamp,
      lastDetectAt,
    ]) {
      if (t == null) continue;
      if (best == null || t.isAfter(best)) best = t;
    }
    return best;
  }

  /// Status at [now]: Connected when anything arrived within 30 s,
  /// Standby when announced but stale, Off when never announced.
  VoxlNodeStatus statusAt(DateTime now) {
    final last = lastSeenAt;
    if (last == null) return VoxlNodeStatus.off;
    if (now.difference(last) <= const Duration(seconds: 30)) {
      return VoxlNodeStatus.connected;
    }
    return VoxlNodeStatus.standby;
  }

  /// Latest pose usable for corroboration geometry at [now]:
  /// state OK, quality ≥ 0.5, and fresher than the 30 s horizon.
  /// Anything else returns null — silence is the safe default.
  VoxlPoseObservation? usablePoseAt(DateTime now) {
    final p = latestPose;
    if (p == null || !p.isUsable || p.isStaleAt(now)) return null;
    return p;
  }
}

class _DriverPoller {
  _DriverPoller({required this.config, required this.driver})
      : status = DriverStatus(
          driverId: driver.driverId,
          label: config.displayLabel,
          enabled: config.enabled,
        );

  final RadioConfig config;
  final RadioDriver driver;
  final DriverStatus status;
  Timer? timer;
  bool busy = false;
}
