/// "The Fetch" — the throwable sensor ball — fused-event model.
///
/// The ball (ESP32-S3, bench sketch `sensor-ball-poc-bench.ino`) emits ONE
/// fused JSON event per trigger, today over serial, later over LoRa:
///
///   {"event":"FUSED","mag_g":1.02,"mic_rms":31772.0,
///    "accel_trip":false,"mic_trip":false,"mmwave_trip":true,
///    "ble_trip":false,"wifi_trip":false,
///    "ble_nearby":15,"wifi_beacons":0,
///    "fix":false,"sats":0,"lat":null,"lon":null,"lora":"NOT_YET"}
///
/// Plus a 10 s heartbeat: {"gps":"status","fix":false,"sats":0}
/// (adds lat/lon when fixed).
///
/// Sensor facts (bench-verified 2026-11-12): BMI160 accel (I2C addr 0x69,
/// SAO high), INMP441 mic (RMS on 24-bit samples, trip threshold 60000),
/// HLK-LD2420 mmWave OT1, GY-NEO6MV2 GPS on UART1 GPIO 41/42 @9600.
/// BLE nearby = presence count only, never identity; Wi-Fi beacons =
/// passive scan count, never joins a network. BLE/Wi-Fi TRIPWIRES learn
/// the transmitters around the ball in the first two radio scans after
/// boot (~10 s; scans run ~5 s apart) — baseline of addresses + RSSI —
/// and trip when a NEW transmitter appears or a known one's RSSI jumps
/// by more than 15 dB. Listen-only throughout — never joins, connects,
/// or impersonates; the ball watches devices (addresses), never who
/// owns them.
///
/// DISTINCT TRANSMITTERS (people-count estimate input): firmware may
/// optionally report WHICH transmitters tripped, as
/// "ble_transmitters":[{"id":"<opaque>","rssi":-71,"new":true}, ...]
/// (same for wifi_transmitters; a bare string entry is an id with no
/// RSSI), and/or counts "ble_new":3 / "wifi_new":1 (distinct new or
/// RSSI-jumped transmitters this scan). Ids are hashed on parse and
/// the raw address is never stored or shown — distinctness is all
/// the app needs, never identity. Today's wire sends neither field:
/// then distinctness can only be inferred from ble_nearby /
/// wifi_beacons count changes (see fetch_people_estimate.dart), and
/// a lone trip bool never becomes a multi-person claim.
///
/// HONEST SCOPE: this is presence/movement data from a ball that hears,
/// feels, and sees motion and reports its own position. Never identity,
/// never a camera feed, never fire-control. Parsing is LENIENT BY
/// DESIGN (same contract as SensorProtocol): malformed input is skipped,
/// never thrown — a chatty broken sender must not take down ingest.
/// Unknown fields are ignored; a future sketch revision must not break
/// today's app.
library;

import 'dart:convert';

/// The five tripwire channels on the ball.
enum FetchTripSensor {
  /// BMI160 |mag − 1g| above 0.35 g.
  accel,

  /// INMP441 RMS above 60000 (24-bit samples).
  mic,

  /// HLK-LD2420 OT1 presence output high.
  mmwave,

  /// New BLE advertiser, or a known one's RSSI jumped > 15 dB.
  ble,

  /// New Wi-Fi BSSID, or a known one's RSSI jumped > 15 dB.
  wifi,
}

/// One distinct BLE/Wi-Fi transmitter that tripped the ball's radio
/// tripwire (new advertiser/BSSID, or RSSI jump > 15 dB). [key] is a
/// hash of the wire id — the raw address is never stored or shown,
/// so this can count distinct devices but can never identify one.
/// A null [key] means the wire reported a transmitter with no id:
/// it counts within its own event but cannot be deduped across
/// events, and the estimator treats it that way.
class FetchTransmitter {
  const FetchTransmitter({
    required this.channel,
    this.key,
    this.rssi,
    this.tripped = true,
  });

  /// ble or wifi.
  final FetchTripSensor channel;

  /// Hashed opaque id (8 hex chars), or null when none was sent.
  final String? key;

  /// RSSI in dBm when reported (sanity-windowed on parse).
  final double? rssi;

  /// False when the wire listed the transmitter as known/untripped
  /// (baseline context) — those never count toward an estimate.
  final bool tripped;
}

/// One fused event from the ball.
class FetchEvent {
  const FetchEvent({
    required this.receivedAt,
    this.magG,
    this.micRms,
    this.accelTrip = false,
    this.micTrip = false,
    this.mmwaveTrip = false,
    this.bleTrip = false,
    this.wifiTrip = false,
    this.bleNearby,
    this.wifiBeacons,
    this.gpsFix = false,
    this.sats,
    this.lat,
    this.lon,
    this.lora,
    this.untrusted = false,
    this.source,
    this.ballId = 'fetch',
    this.meshed = false,
    this.meshLinks = const [],
    this.mmwaveRangeM,
    this.bleRssi,
    this.wifiRssi,
    this.bleTransmitters = const [],
    this.wifiTransmitters = const [],
    this.bleNewCount,
    this.wifiNewCount,
    this.headingTrueDeg,
    this.headingMagDeg,
    this.declinationDeg,
    this.compassQuality,
    this.magFieldUt,
  });

  /// When Outride received it (the ball sends no timestamp; the
  /// sketch's events are real-time, so receive time is the event time).
  final DateTime receivedAt;

  /// |acceleration| magnitude in g. ~1.0 at rest.
  final double? magG;

  /// INMP441 RMS on 24-bit samples. Trip threshold 60000.
  final double? micRms;

  final bool accelTrip;
  final bool micTrip;
  final bool mmwaveTrip;

  /// BLE tripwire: new advertiser, or RSSI jump > 15 dB.
  final bool bleTrip;

  /// Wi-Fi tripwire: new BSSID, or RSSI jump > 15 dB.
  final bool wifiTrip;

  /// BLE advertisers seen in this snapshot (presence count only).
  final int? bleNearby;

  /// Wi-Fi beacons seen in this snapshot (passive scan count).
  final int? wifiBeacons;

  /// GPS fix at event time (false = no fix; lat/lon are null then).
  final bool gpsFix;

  /// Satellites in view at event time.
  final int? sats;

  /// Ball position (WGS-84) when fixed. Null = no fix; never 0,0.
  final double? lat;
  final double? lon;

  /// Link the event arrived on ("NOT_YET" while the bench runs over
  /// serial; a LoRa link name later). Informational only.
  final String? lora;

  /// True when the event arrived over the LR20 LoRa link: raw,
  /// unauthenticated LoRa, no encryption — the ball's reports are
  /// UNTRUSTED by construction (see [tryParseBinaryJson]). Bench
  /// serial events (FUSED JSON) stay false: that path is a local
  /// wired feed, not a radio link anyone can spoof from the air.
  final bool untrusted;

  /// Where the event came from, when known — 'lr20-fetch' for LR20
  /// bridge datagrams. Null for the bench serial path.
  final String? source;

  /// Which ball reported: 'fetch' for the primary/legacy ball
  /// (no id on the wire), else the wire id (ball_id / fetch_id /
  /// sensor suffix). Sanitized, never empty.
  final String ballId;

  /// True when this report arrived over the Meshtastic mesh
  /// (via/mesh/source says so, or mesh_links are present).
  final bool meshed;

  /// Mesh neighbor ids the ball reported hearing (ball ids or
  /// meshtastic:!hex node ids). Empty = none reported.
  final List<String> meshLinks;

  /// LD2420 UART range-gate distance in metres, when the firmware
  /// sends it (mmwave_range_m). Null on today's OT1-only wire —
  /// then mmWave range is honestly "inside the ≤8 m zone", no more.
  final double? mmwaveRangeM;

  /// Strongest/new BLE / Wi-Fi RSSI in dBm when reported; feeds a
  /// rough path-loss distance estimate. Null when not on the wire.
  final double? bleRssi;
  final double? wifiRssi;

  /// Distinct transmitters the wire says tripped (hashed ids).
  /// Empty on today's wire — see the file doc.
  final List<FetchTransmitter> bleTransmitters;
  final List<FetchTransmitter> wifiTransmitters;

  /// Distinct new/jumped transmitter count this scan, when the wire
  /// sends a count but no list ("ble_new" / "wifi_new"). Null = not
  /// reported; never inferred here.
  final int? bleNewCount;
  final int? wifiNewCount;

  /// Live ball compass (LIS3MDL, when fitted): sensor-front heading.
  /// True only when declination applied on ball; else magnetic +
  /// declination/GPS for Outride WMM conversion. Null = no compass.
  final double? headingTrueDeg;
  final double? headingMagDeg;
  final double? declinationDeg;
  final double? compassQuality; // 0..1 calibration/field sanity
  final double? magFieldUt;
  static double? headingOf(Object? v) {
    final h = _fin(v);
    return h == null ? null : h % 360;
  }

  /// Tripping transmitters on [channel] (ble/wifi only).
  List<FetchTransmitter> transmittersFor(FetchTripSensor channel) =>
      switch (channel) {
        FetchTripSensor.ble => bleTransmitters,
        FetchTripSensor.wifi => wifiTransmitters,
        _ => const [],
      };

  int? newCountFor(FetchTripSensor channel) => switch (channel) {
        FetchTripSensor.ble => bleNewCount,
        FetchTripSensor.wifi => wifiNewCount,
        _ => null,
      };

  /// Which tripwires fired on this event, in display order.
  List<FetchTripSensor> get trippedSensors {
    final out = <FetchTripSensor>[];
    if (accelTrip) out.add(FetchTripSensor.accel);
    if (micTrip) out.add(FetchTripSensor.mic);
    if (mmwaveTrip) out.add(FetchTripSensor.mmwave);
    if (bleTrip) out.add(FetchTripSensor.ble);
    if (wifiTrip) out.add(FetchTripSensor.wifi);
    return out;
  }

  bool get anyTrip => trippedSensors.isNotEmpty;

  bool tripped(FetchTripSensor sensor) => switch (sensor) {
        FetchTripSensor.accel => accelTrip,
        FetchTripSensor.mic => micTrip,
        FetchTripSensor.mmwave => mmwaveTrip,
        FetchTripSensor.ble => bleTrip,
        FetchTripSensor.wifi => wifiTrip,
      };

  /// Mic RMS as a fraction of the 60000 trip line (for the gauge).
  /// Null when the event carries no mic reading.
  double? get micRmsVsTrip =>
      micRms == null ? null : (micRms! / micTripThreshold).clamp(0.0, 4.0);

  /// Trip threshold for the INMP441 RMS (24-bit samples).
  static const double micTripThreshold = 60000.0;

  /// Parse one decoded-JSON map. Returns null when it is not a Fetch
  /// fused event, or when a fix claim has no valid coordinates.
  /// Out-of-range gauge values (mag_g / mic_rms) drop the FIELD,
  /// never the event: the live sketch emits mag_g -1.000 when the
  /// BMI160 read fails, and that event may carry the trip report the
  /// operator most needs. Never throws. Unknown fields are ignored.
  static FetchEvent? tryParseJson(Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    try {
      return _parse(j, receivedAt ?? DateTime.now());
    } catch (_) {
      return null;
    }
  }

  /// Parse one JSON text line (serial / UDP datagram body). Returns
  /// null when it is not a Fetch fused event. Never throws.
  static FetchEvent? tryParseLine(String line, {DateTime? receivedAt}) {
    final t = line.trim();
    if (!t.startsWith('{')) return null;
    try {
      final j = jsonDecode(t);
      if (j is! Map<String, dynamic>) return null;
      return tryParseJson(j, receivedAt: receivedAt);
    } catch (_) {
      return null;
    }
  }

  static FetchEvent? _parse(Map<String, dynamic> j, DateTime now) {
    if ('${j['event']}'.toUpperCase() != 'FUSED') return null;

    // A corrupt or out-of-range gauge value drops the FIELD, never
    // the event (see the doc on tryParseJson): a failed accel read
    // must not delete a real trip report from another sensor.
    final magG = _ranged(_fin(j['mag_g']), 0, 50);
    final micRms = _ranged(_fin(j['mic_rms']), 0, 100000000);

    var gpsFix = _bool(j['fix']);
    double? lat, lon;
    final la = j['lat'];
    final lo = j['lon'];
    // A position without a fix is not a position: lat/lon are only
    // accepted when the fix flag says fixed. Stale coordinates from
    // before the fix was lost must never be plotted.
    //
    // Conversely, a fix claim WITHOUT valid coordinates is
    // contradictory data — reject the event rather than showing a
    // "FIX" with nowhere to point at.
    if (gpsFix) {
      if (la is! num ||
          lo is! num ||
          !la.isFinite ||
          !lo.isFinite ||
          la.abs() > 90 ||
          lo.abs() > 180) {
        return null;
      }
      if (la != 0 || lo != 0) {
        lat = la.toDouble();
        lon = lo.toDouble();
      } else {
        // (0, 0) is a null-island lie, not a position: drop it — and
        // drop the fix claim with it, so no consumer can read "FIX"
        // with nowhere to point at.
        gpsFix = false;
      }
    }

    final sats = j['sats'];
    final ble = j['ble_nearby'];
    final wifi = j['wifi_beacons'];
    return FetchEvent(
      receivedAt: now,
      magG: magG,
      micRms: micRms,
      accelTrip: _bool(j['accel_trip']),
      micTrip: _bool(j['mic_trip']),
      mmwaveTrip: _bool(j['mmwave_trip']),
      bleTrip: _bool(j['ble_trip']),
      wifiTrip: _bool(j['wifi_trip']),
      bleNearby:
          ble is num && ble.isFinite ? ble.toInt().clamp(0, 10000) : null,
      wifiBeacons:
          wifi is num && wifi.isFinite ? wifi.toInt().clamp(0, 10000) : null,
      gpsFix: gpsFix,
      sats: sats is num && sats.isFinite ? sats.toInt().clamp(0, 64) : null,
      lat: lat,
      lon: lon,
      lora: j['lora'] is String && (j['lora'] as String).isNotEmpty
          ? '${j['lora']}'
          : null,
      ballId: ballIdOf(j),
      meshed: meshedOf(j),
      meshLinks: meshLinksOf(j),
      mmwaveRangeM: rangeMOf(j),
      bleRssi: rssiOf(j['ble_rssi']),
      wifiRssi: rssiOf(j['wifi_rssi']),
      bleTransmitters: transmittersOf(j, FetchTripSensor.ble),
      wifiTransmitters: transmittersOf(j, FetchTripSensor.wifi),
      bleNewCount: newCountOf(j, FetchTripSensor.ble),
      wifiNewCount: newCountOf(j, FetchTripSensor.wifi),
      headingTrueDeg: headingOf(j['heading_true_deg']),
      headingMagDeg: headingOf(j['heading_mag_deg'] ?? j['compass_mag_deg']),
      declinationDeg: _ranged(_fin(j['declination_deg']), -180, 180),
      compassQuality: _ranged(_fin(j['compass_quality']), 0, 1),
      magFieldUt: _ranged(_fin(j['mag_field_ut']), 0, 200),
    );
  }

  /// Parse one LR20 bridge Sensor Protocol BINARY datagram:
  ///
  ///   {"type":"sensor_obs","obs":"BINARY","sensor":"lr20:fetch-ball",
  ///    "triggered":true,"zone":"fetch-ball",
  ///    "zone_label":"fetch-ball mmwave+ble","t":<unix s>,
  ///    "mag_g":1.02,"mic_rms":31772.0,"ble_nearby":15,
  ///    "wifi_beacons":0,"sats":7,"lora":"LR20",
  ///    "accel_trip":false,"mic_trip":false,"mmwave_trip":true,
  ///    "ble_trip":false,"wifi_trip":false,
  ///    "bfi_trip":false,"bfi_armed":false,"bfi_rate_hz":0.0,
  ///    "source":"lr20-fetch","trust":"untrusted",
  ///    "lat":35.12,"lon":-79.01}   // present ONLY with a GPS fix
  ///
  /// Returns null when it is not an LR20 Fetch BINARY datagram, or
  /// when it is one but malformed. Never throws. Same lenient
  /// contract as [tryParseJson]: a bad gauge field drops the FIELD,
  /// never the event.
  ///
  /// Rules (each load-bearing, each tested):
  /// - Only sensor id 'lr20:fetch-ball' is ours. Any other sensor's
  ///   BINARY datagram belongs to the SENSOR BUS, never to Fetch.
  /// - The five trip bools are the source of truth. `triggered` is
  ///   the bridge's OR of them; when absent it is derived from the
  ///   bools. `zone`/`zone_label` are evidence-view context only —
  ///   the app parser reads them only on the MOTION arm, so they are
  ///   NOT read here and must never be presented as parsed fields.
  /// - BFI extras (bfi_trip/bfi_armed/bfi_rate_hz) are NEVER read:
  ///   BFI is DEAD per the Dec 7, 2026 bench verdict (cbr 0,
  ///   mgmt_seen 2770). A datagram whose ONLY trip is bfi_trip
  ///   therefore parses as no-trip.
  /// - Fix = lat/lon present. No-fix datagrams carry NO lat/lon keys
  ///   at all — never zero-filled, never stale. A partial position
  ///   (lat without lon, or a non-numeric coordinate) is
  ///   contradictory data, so the datagram is malformed. (0, 0) is a
  ///   null-island lie, not a position: it drops the fix claim.
  /// - Malformed = a `triggered` value that is not a bool/number/
  ///   "true"/"false" string, or a partial/non-numeric position.
  /// - The bridge's `t` (unix seconds) is the event time when sane;
  ///   otherwise receive time — the bridge, unlike the bench sketch,
  ///   sends a clock.
  /// - Every event parsed here is UNTRUSTED (source 'lr20-fetch'):
  ///   unauthenticated raw LoRa, no encryption.
  static FetchEvent? tryParseBinaryJson(Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    try {
      return _parseBinary(j, receivedAt ?? DateTime.now());
    } catch (_) {
      return null;
    }
  }

  static FetchEvent? _parseBinary(Map<String, dynamic> j, DateTime now) {
    if ('${j['type']}' != 'sensor_obs') return null;
    if ('${j['obs']}'.toUpperCase() != 'BINARY') return null;
    final sensor = '${j['sensor']}';
    if (sensor != 'lr20:fetch-ball' && !sensor.startsWith('lr20:fetch-ball:')) {
      return null;
    }

    // `triggered` is the bridge's OR of the five trip bools. When it
    // is present it must be a sane truth value; garbage (a list, an
    // object, an arbitrary string) is malformed, not a quiet report.
    // When absent, derive it from the trip bools — the bools are the
    // source of truth either way, so a missing `triggered` never
    // changes the event, only whether we can sanity-check it.
    final t = j['triggered'];
    if (t != null) {
      final sane = t is bool ||
          t is num ||
          (t is String &&
              (t.toLowerCase() == 'true' ||
                  t.toLowerCase() == 'false' ||
                  t == '1' ||
                  t == '0'));
      if (!sane) return null;
    }

    final magG = _ranged(_fin(j['mag_g']), 0, 50);
    final micRms = _ranged(_fin(j['mic_rms']), 0, 100000000);

    // Fix = lat/lon present. No-fix datagrams carry neither key.
    // One without the other (or a non-numeric coordinate) is
    // contradictory — malformed, never half-plotted.
    final hasLat = j.containsKey('lat') && j['lat'] != null;
    final hasLon = j.containsKey('lon') && j['lon'] != null;
    var gpsFix = false;
    double? lat, lon;
    if (hasLat || hasLon) {
      if (!hasLat || !hasLon) return null;
      final la = j['lat'];
      final lo = j['lon'];
      if (la is! num ||
          lo is! num ||
          !la.isFinite ||
          !lo.isFinite ||
          la.abs() > 90 ||
          lo.abs() > 180) {
        return null;
      }
      if (la != 0 || lo != 0) {
        gpsFix = true;
        lat = la.toDouble();
        lon = lo.toDouble();
      }
      // (0, 0): not a position — fix stays false, coords stay null.
    }

    // The bridge's `t` (unix seconds) is the event time when sane;
    // otherwise receive time. "Sane" here is tighter than the
    // SensorProtocol window: FetchDriver prunes events older than
    // 10 min on ingest, so a bridge clock far behind the app clock
    // would make every event vanish the moment it lands (a stale
    // `t` must never delete a live trip report). Only honor `t`
    // when it is within the prune window and not ahead of the app
    // clock by more than skew tolerance.
    var at = now;
    final ts = j['t'];
    if (ts is num && ts.isFinite) {
      final bt =
          DateTime.fromMillisecondsSinceEpoch((ts * 1000).round(), isUtc: true);
      if (!bt.isBefore(now.subtract(const Duration(minutes: 10))) &&
          !bt.isAfter(now.add(const Duration(minutes: 5)))) {
        // Local time: the Fetch screen renders receivedAt.hour
        // directly, and a UTC value here displayed 5 h off in EST.
        at = bt.toLocal();
      }
    }

    final sats = j['sats'];
    final ble = j['ble_nearby'];
    final wifi = j['wifi_beacons'];
    return FetchEvent(
      receivedAt: at,
      magG: magG,
      micRms: micRms,
      accelTrip: _bool(j['accel_trip']),
      micTrip: _bool(j['mic_trip']),
      mmwaveTrip: _bool(j['mmwave_trip']),
      bleTrip: _bool(j['ble_trip']),
      wifiTrip: _bool(j['wifi_trip']),
      bleNearby:
          ble is num && ble.isFinite ? ble.toInt().clamp(0, 10000) : null,
      wifiBeacons:
          wifi is num && wifi.isFinite ? wifi.toInt().clamp(0, 10000) : null,
      gpsFix: gpsFix,
      sats: sats is num && sats.isFinite ? sats.toInt().clamp(0, 64) : null,
      lat: lat,
      lon: lon,
      lora: j['lora'] is String && (j['lora'] as String).isNotEmpty
          ? '${j['lora']}'
          : null,
      untrusted: true,
      source: 'lr20-fetch',
      ballId: ballIdOf(j,
          sensorSuffix: sensor.startsWith('lr20:fetch-ball:')
              ? sensor.substring('lr20:fetch-ball:'.length)
              : null),
      meshed: meshedOf(j),
      meshLinks: meshLinksOf(j),
      mmwaveRangeM: rangeMOf(j),
      bleRssi: rssiOf(j['ble_rssi']),
      wifiRssi: rssiOf(j['wifi_rssi']),
      bleTransmitters: transmittersOf(j, FetchTripSensor.ble),
      wifiTransmitters: transmittersOf(j, FetchTripSensor.wifi),
      bleNewCount: newCountOf(j, FetchTripSensor.ble),
      wifiNewCount: newCountOf(j, FetchTripSensor.wifi),
      headingTrueDeg: headingOf(j['heading_true_deg']),
      headingMagDeg: headingOf(j['heading_mag_deg'] ?? j['compass_mag_deg']),
      declinationDeg: _ranged(_fin(j['declination_deg']), -180, 180),
      compassQuality: _ranged(_fin(j['compass_quality']), 0, 1),
      magFieldUt: _ranged(_fin(j['mag_field_ut']), 0, 200),
    );
  }

  /// Distinct-tripping-transmitter list for [channel], lenient like
  /// everything here: garbage entries drop, the event survives.
  /// Accepts ble_transmitters / ble_devices / ble_new_transmitters
  /// (wifi_ equivalents). Entries: "id" string, or a map with
  /// id/hash/addr/mac/bssid + optional rssi + new/tripped flags.
  /// Ids are FNV-1a hashed; the raw address is never retained.
  /// Capped at 32 per channel (flood guard), deduped by key.
  static List<FetchTransmitter> transmittersOf(
      Map<String, dynamic> j, FetchTripSensor channel) {
    final p = channel == FetchTripSensor.ble ? 'ble' : 'wifi';
    dynamic v;
    for (final k in [
      '${p}_transmitters',
      '${p}_devices',
      '${p}_new_transmitters'
    ]) {
      if (j[k] is List) {
        v = j[k];
        break;
      }
    }
    if (v is! List) return const [];
    final out = <FetchTransmitter>[];
    final seenKeys = <String>{};
    for (final e in v.take(64)) {
      if (out.length >= 32) break;
      String? rawId;
      double? rssi;
      var tripped = true;
      if (e is String || e is num) {
        rawId = '$e';
      } else if (e is Map) {
        for (final k in ['id', 'hash', 'addr', 'mac', 'bssid', 'address']) {
          if (e[k] is String || e[k] is num) {
            rawId = '${e[k]}';
            break;
          }
        }
        rssi = rssiOf(e['rssi']);
        // Explicit known/untripped entries are baseline context.
        if (_bool(e['known']) ||
            (e.containsKey('new') && !_bool(e['new'])) ||
            (e.containsKey('tripped') && !_bool(e['tripped']))) {
          tripped = false;
        }
      } else {
        continue;
      }
      final key = (rawId == null || rawId.trim().isEmpty)
          ? null
          : hashTransmitterId(rawId);
      if (key != null && !seenKeys.add(key)) continue;
      out.add(FetchTransmitter(
          channel: channel, key: key, rssi: rssi, tripped: tripped));
    }
    return out;
  }

  /// "ble_new" / "ble_new_count" / "ble_tripped_count" (wifi_
  /// equivalents): distinct tripping transmitters this scan.
  /// Out-of-range drops the field, never the event.
  static int? newCountOf(Map<String, dynamic> j, FetchTripSensor channel) {
    final p = channel == FetchTripSensor.ble ? 'ble' : 'wifi';
    for (final k in ['${p}_new', '${p}_new_count', '${p}_tripped_count']) {
      final v = j[k];
      if (v is num && v.isFinite) {
        final n = v.toInt();
        return (n >= 0 && n <= 64) ? n : null;
      }
    }
    return null;
  }

  /// FNV-1a 32-bit hash of a wire transmitter id, 8 hex chars.
  /// Distinctness only — not reversible to an address by design
  /// intent, and the raw id is discarded by the caller.
  static String hashTransmitterId(String raw) {
    var h = 0x811c9dc5;
    for (final c in raw.trim().toLowerCase().codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// LD2420 range gate: 0.2–8 m rated (gates to ~11 m); accept
  /// 0.1–12, drop anything else as a bad field, keep the event.
  static double? rangeMOf(Map<String, dynamic> j) =>
      _ranged(_fin(j['mmwave_range_m']), 0.1, 12);

  /// RSSI dBm sanity window; outside it the field is dropped.
  static double? rssiOf(dynamic v) => _ranged(_fin(v), -110, -20);

  /// Sanitized ball id from ball_id/fetch_id/id or sensor suffix.
  static String ballIdOf(Map<String, dynamic> j, {String? sensorSuffix}) {
    for (final v in [sensorSuffix, j['ball_id'], j['fetch_id']]) {
      if (v is String || v is num) {
        final id = '$v'.trim().toLowerCase();
        if (RegExp(r'^[a-z0-9][a-z0-9_-]{0,23}$').hasMatch(id)) {
          return id == 'fetch-ball' ? 'fetch' : id;
        }
      }
    }
    return 'fetch';
  }

  static bool meshedOf(Map<String, dynamic> j) {
    if (_bool(j['meshed']) || _bool(j['mesh'])) return true;
    for (final k in ['via', 'mesh', 'source', 'lora', 'link']) {
      final v = j[k];
      if (v is String && v.toLowerCase().contains('meshtastic')) {
        return true;
      }
    }
    return meshLinksOf(j).isNotEmpty;
  }

  static List<String> meshLinksOf(Map<String, dynamic> j) {
    final v = j['mesh_links'] ?? j['neighbors'] ?? j['mesh_neighbors'];
    if (v is! List) return const [];
    final out = <String>[];
    for (final e in v.take(16)) {
      if (e is! String && e is! num && e is! Map) continue;
      var id = e is Map ? '${e['id'] ?? e['node'] ?? ''}' : '$e';
      id = id.trim().toLowerCase();
      if (id == 'fetch-ball') id = 'fetch';
      if (id.startsWith('fetch:')) id = id.substring(6);
      final t = id;
      if (RegExp(r'^[a-z0-9!][a-z0-9!:_-]{0,31}$').hasMatch(t) &&
          !out.contains(t)) {
        out.add(t);
      }
    }
    return out;
  }

  static double? _fin(dynamic v) =>
      v is num && v.isFinite ? v.toDouble() : null;

  /// Keep [v] when it lies in [lo]..[hi]; otherwise null. The caller
  /// keeps the event and its trip flags — only the gauge field is lost.
  static double? _ranged(double? v, double lo, double hi) =>
      v == null || v < lo || v > hi ? null : v;

  /// Booleans, lenient: true/false, 1/0, "true"/"false". Missing or
  /// anything else = false (no trip reported). Older sketch revisions
  /// have no ble_trip/wifi_trip fields at all — those events predate
  /// the radio tripwires, so "not reported" is the honest read.
  static bool _bool(dynamic v) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) return v.toLowerCase() == 'true' || v == '1';
    return false;
  }
}

/// The ball's 10 s GPS heartbeat: {"gps":"status","fix":...,"sats":...}.
/// Carries position when fixed; nulls when not. Same lenient contract
/// as [FetchEvent]: malformed input is skipped, never thrown.
class FetchGpsStatus {
  const FetchGpsStatus({
    required this.receivedAt,
    this.gpsFix = false,
    this.sats,
    this.lat,
    this.lon,
    this.ballId = 'fetch',
    this.meshed = false,
    this.meshLinks = const [],
    this.untrusted = false,
  });

  final DateTime receivedAt;
  final bool gpsFix;
  final int? sats;
  final double? lat;
  final double? lon;
  final String ballId;
  final bool meshed;
  final List<String> meshLinks;
  final bool untrusted;

  /// Age of this status reading.
  Duration ageAt(DateTime now) => now.difference(receivedAt);

  static FetchGpsStatus? tryParseJson(Map<String, dynamic> j,
      {DateTime? receivedAt}) {
    try {
      return _parse(j, receivedAt ?? DateTime.now());
    } catch (_) {
      return null;
    }
  }

  static FetchGpsStatus? tryParseLine(String line, {DateTime? receivedAt}) {
    final t = line.trim();
    if (!t.startsWith('{')) return null;
    try {
      final j = jsonDecode(t);
      if (j is! Map<String, dynamic>) return null;
      return tryParseJson(j, receivedAt: receivedAt);
    } catch (_) {
      return null;
    }
  }

  static FetchGpsStatus? _parse(Map<String, dynamic> j, DateTime now) {
    if ('${j['gps']}'.toLowerCase() != 'status') return null;
    var gpsFix = FetchEvent._bool(j['fix']);
    double? lat, lon;
    final la = j['lat'];
    final lo = j['lon'];
    // Same rule as FetchEvent: no fix, no position — and a fix claim
    // without valid coordinates is contradictory, so reject it.
    if (gpsFix) {
      if (la is! num ||
          lo is! num ||
          !la.isFinite ||
          !lo.isFinite ||
          la.abs() > 90 ||
          lo.abs() > 180) {
        return null;
      }
      if (la != 0 || lo != 0) {
        lat = la.toDouble();
        lon = lo.toDouble();
      } else {
        // (0, 0) is not a position: drop the fix claim with it.
        gpsFix = false;
      }
    }
    final sats = j['sats'];
    return FetchGpsStatus(
      receivedAt: now,
      gpsFix: gpsFix,
      sats: sats is num && sats.isFinite ? sats.toInt().clamp(0, 64) : null,
      lat: lat,
      lon: lon,
      ballId: FetchEvent.ballIdOf(j),
      meshed: FetchEvent.meshedOf(j),
      meshLinks: FetchEvent.meshLinksOf(j),
      untrusted: FetchEvent.meshedOf(j) || '${j['source']}'.contains('lr20'),
    );
  }
}
