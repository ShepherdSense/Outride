/// AryaOS cooperative-track ingest (EXPERIMENTAL, 2026-12-11).
///
/// AryaOS (github.com/snstac/aryaos, Apache-2.0) is a Raspberry Pi
/// gateway that republishes cooperative broadcasts — ADS-B
/// aircraft, AIS vessels, Remote ID drones, DJI DroneID — as CoT
/// tracks. Outride listens on the same CoT multicast group it
/// already ingests (239.2.3.1:6969 default) and classifies those
/// events here. Receive-only: Outride never transmits to AryaOS
/// and never tasks it.
///
/// CORROBORATION CONTRACT (structural, same as the emitter path):
///  - cooperative tracks corroborate/upgrade an existing Outride
///    track only (spatial coincidence, boost >= 0, freshness
///    gated); they never originate a track, never create a
///    tripwire alert, and never veto or downgrade anything;
///  - these are BROADCASTS: an RF-silent drone emits no ADS-B, no
///    Remote ID, no DroneID. Absence of a cooperative track means
///    nothing, and the UI wording says so;
///  - identity is a claim: an ICAO hex / MMSI / serial in a
///    broadcast is what the emitter chose to send, rendered as a
///    claim, never as verified identity.
///
/// Classification is by CoT type + uid/remarks conventions of the
/// AryaOS feed tools (adsbcot / aiscot / dronecot family). Anything
/// that does not match a known cooperative shape is NOT kept —
/// the listener stays narrow on purpose (friendly platforms and
/// PREDATOR- emitters keep their own paths).
library;

/// Which cooperative broadcast a track came from.
enum AryaSource {
  /// ADS-B aircraft (1090 MHz / UAT broadcast).
  adsb,

  /// AIS vessel (marine broadcast).
  ais,

  /// ASTM Remote ID drone broadcast.
  remoteId,

  /// DJI DroneID broadcast.
  droneId,
}

extension AryaSourceLabel on AryaSource {
  /// Plain-language source name for rows/evidence.
  String get label => switch (this) {
        AryaSource.adsb => 'ADS-B',
        AryaSource.ais => 'AIS',
        AryaSource.remoteId => 'Remote ID',
        AryaSource.droneId => 'DroneID',
      };

  /// Track class word: what kind of thing this broadcast claims
  /// to be. Never a type identification beyond the broadcast.
  String get trackClass => switch (this) {
        AryaSource.adsb => 'aircraft',
        AryaSource.ais => 'vessel',
        AryaSource.remoteId => 'drone',
        AryaSource.droneId => 'drone',
      };
}

/// Which gateway/feed republished a cooperative track.
enum CooperativeFeed { aryaos, sparrow }

extension CooperativeFeedLabel on CooperativeFeed {
  String get label => switch (this) {
        CooperativeFeed.aryaos => 'AryaOS',
        CooperativeFeed.sparrow => 'Sparrow DroneID',
      };
}

/// What a cooperative CoT point represents. Only [drone] (and
/// ADS-B aircraft) may corroborate an air track; operator, home,
/// and receiver points are listed for awareness and never vote
/// (an operator point near a track is a person, not evidence).
enum CooperativeKind { drone, operator, home, receiver, other }

/// One cooperative track observation from a CoT event.
class CooperativeTrack {
  const CooperativeTrack({
    required this.uid,
    required this.callsign,
    required this.type,
    required this.source,
    required this.lat,
    required this.lon,
    required this.time,
    this.haeM,
    this.courseDeg,
    this.speedMps,
    this.remarks,
    this.identityClaim,
    this.feed = CooperativeFeed.aryaos,
    this.kind = CooperativeKind.drone,
  });

  final String uid;
  final String callsign;

  /// CoT type string as received, e.g. `a-n-A-C-F`.
  final String type;
  final AryaSource source;
  final double lat;
  final double lon;
  final DateTime time; // UTC, from the event's time attribute
  final double? haeM;
  final double? courseDeg;
  final double? speedMps;

  /// Raw `<remarks>` text when present (truncated at parse).
  final String? remarks;

  /// Broadcast identity claim (ICAO hex / MMSI / serial) when one
  /// could be read from uid/remarks. A claim, never verified.
  final String? identityClaim;
  final CooperativeFeed feed;
  final CooperativeKind kind;

  /// Dedupe key across paths: source + normalized identity claim
  /// when present, else the CoT uid. A Remote ID drone heard both
  /// directly (BLE/Wi-Fi receiver) and via AryaOS carries the same
  /// serial claim, so the two paths collapse to one track here.
  String get dedupeKey {
    if (kind != CooperativeKind.drone) {
      return '${feed.name}:${kind.name}:${uid.trim().toUpperCase()}';
    }
    final id = identityClaim?.trim().toUpperCase();
    if (id != null && id.isNotEmpty) {
      // One drone, one vote: Remote ID and DJI DroneID claims for
      // the same serial collapse across AryaOS/Sparrow/direct paths.
      if (source == AryaSource.remoteId ||
          source == AryaSource.droneId) {
        return 'rid:$id';
      }
      return '${source.name}:$id';
    }
    return '${source.name}:uid:${uid.trim().toUpperCase()}';
  }

  /// Display label: callsign when present, else identity claim,
  /// else uid. Always prefixed by source in evidence wording —
  /// this is the bare name.
  String get displayName {
    if (callsign.trim().isNotEmpty) return callsign.trim();
    final id = identityClaim?.trim();
    if (id != null && id.isNotEmpty) return id;
    return uid;
  }
}

/// Corroboration boost class for a cooperative coincidence: the
/// same upgrade-only 0.10 class as emitter/vision corroboration.
/// NEVER negative; no code path here subtracts.
const double kCooperativeBoost = 0.10;

/// Evidence wording. Honesty contract: "coincident", never
/// "confirmed"; the broadcast is a claim; absence means nothing.
String cooperativeEvidenceLine(CooperativeTrack t, double distanceM) =>
    '${t.source.label} ${t.displayName} (${t.source.trackClass} '
    'broadcast claim) coincident with track '
    '(${distanceM.toStringAsFixed(0)}m) — consistent with, '
    'not confirmed';

/// Classify one CoT event as an AryaOS cooperative track, or null
/// when it is not a known cooperative shape.
///
/// Inputs are the already-validated event fields (the listener
/// owns position/time hygiene). [remarks] is the raw remarks text
/// when present.
///
/// Positive evidence is REQUIRED — a bare air/sea CoT type is not
/// enough (any TAK user can emit one, including Outride itself;
/// review B2, 2026-12-11). Recognised shapes, per AryaOS research
/// (docs/aryaos.md; labels there):
///  - ADS-B: uid `ICAO-<hex>` (WIDELY REPORTED), or an explicit
///    ADS-B/ICAO token marker, or AryaOS provenance
///    (`aryaos-<suffix>` COT_HOST_ID in remarks, CONFIRMED) with an
///    adsbcot air type (`a-n-A-C-F`/`a-n-A-C-H`, WIDELY REPORTED;
///    TIS-B `a-u-A`);
///  - AIS: type `a-u-S-X-M` (CONFIRMED default), MMSI-shaped uid,
///    or an AIS/MMSI token marker on a sea-dimension type;
///  - Remote ID / DroneID: explicit token markers (drone type
///    strings are UNREAD in primary docs — never guessed), or
///    AryaOS provenance with a small-UAS air type.
/// Friendly (`a-f-*`) and hostile (`a-h-*`) events are NEVER
/// cooperative tracks here. Ground (`a-*-G*`) is refused. Markers
/// match on token boundaries, so callsign "KAISER" is not AIS.
AryaSource? classifyCooperative({
  required String uid,
  required String callsign,
  required String type,
  String? remarks,
}) {
  final t = type.trim();
  if (t.isEmpty) return null;
  if (t.startsWith('a-f-') || t.startsWith('a-h-')) return null;
  final parts = t.split('-');
  final dimension = parts.length >= 3 ? parts[2] : '';
  if (dimension == 'G') return null;

  final uidU = uid.trim().toUpperCase();
  final text = '${uid.toLowerCase()} ${callsign.toLowerCase()} '
      '${(remarks ?? '').toLowerCase()}';
  bool token(String needle) =>
      RegExp('(^|[^a-z0-9])${RegExp.escape(needle)}([^a-z0-9]|\$)')
          .hasMatch(text);
  // AryaOS provenance: COT_HOST_ID=aryaos-<suffix> stamped into
  // remarks/flow-tags by the PyTAK tools (CONFIRMED).
  final aryaosProvenance =
      RegExp(r'(^|[^a-z0-9])aryaos-[a-z0-9]+').hasMatch(text);

  final droneMarker = token('droneid') || token('dji');
  final ridMarker = token('remoteid') ||
      token('remote id') ||
      token('remote-id') ||
      token('astm');
  if ((droneMarker || ridMarker) && dimension == 'A') {
    return droneMarker ? AryaSource.droneId : AryaSource.remoteId;
  }
  if (dimension == 'A' &&
      (uidU.startsWith('ICAO-') ||
          token('adsb') ||
          token('ads-b') ||
          token('icao'))) {
    return AryaSource.adsb;
  }
  if (dimension == 'S' &&
      (t == 'a-u-S-X-M' ||
          RegExp(r'^(MMSI-)?\d{9}\$').hasMatch(uidU) ||
          token('ais') ||
          token('mmsi'))) {
    return AryaSource.ais;
  }
  if (aryaosProvenance && dimension == 'A') {
    if (t.contains('-A-M-H') || t.contains('-A-C-H')) {
      // Small-UAS shape from a proven AryaOS box: generic drone
      // broadcast bucket (exact drone type strings UNREAD).
      return AryaSource.remoteId;
    }
    if (t == 'a-n-A-C-F' || t == 'a-u-A') return AryaSource.adsb;
  }
  if (aryaosProvenance && dimension == 'S') return AryaSource.ais;
  return null;
}

/// Read a broadcast identity claim (ICAO hex / MMSI / serial) from
/// uid/remarks, or null. Anchored to known uid shapes so free-text
/// remarks (e.g. "squawk 123456") never become a dedupe key
/// (review S4). A claim, never verified identity.
String? identityClaimFor(
  AryaSource source, {
  required String uid,
  String? remarks,
}) {
  final uidU = uid.trim().toUpperCase();
  switch (source) {
    case AryaSource.adsb:
      final m = RegExp(r'^ICAO-([0-9A-F]{6})$').firstMatch(uidU);
      if (m != null) return m.group(1);
      final r = RegExp(r'(?:ICAO|ADS-?B)[^0-9A-F]*([0-9A-F]{6})\b')
          .firstMatch((remarks ?? '').toUpperCase());
      return r?.group(1);
    case AryaSource.ais:
      final m = RegExp(r'^(?:MMSI-)?(\d{9})$').firstMatch(uidU);
      if (m != null) return m.group(1);
      final r = RegExp(r'MMSI[^0-9]*(\d{9})\b')
          .firstMatch((remarks ?? '').toUpperCase());
      return r?.group(1);
    case AryaSource.remoteId:
    case AryaSource.droneId:
      // Serial in remarks ("serial ABC123...") wins; else the uid
      // tail after the last separator when serial-shaped.
      final r = RegExp(r'SERIAL[^A-Z0-9]*([A-Z0-9]{6,})')
          .firstMatch((remarks ?? '').toUpperCase());
      if (r != null) return r.group(1);
      final tail = uidU.split(RegExp(r'[-_:]')).last.trim();
      if (tail.length >= 6 &&
          RegExp(r'^[A-Z0-9]+$').hasMatch(tail) &&
          RegExp(r'[0-9]').hasMatch(tail)) {
        return tail;
      }
      return null;
  }
}

/// Sparrow DroneID CoT classification (EXPERIMENTAL, 2026-12-11).
///
/// Sparrow DroneID (ghostop14/sparrow-wifi, GPL-3.0) decodes
/// ASTM Remote ID + DJI DroneID broadcasts and republishes them
/// as CoT, default UDP multicast 239.2.3.1:6969 — the group this
/// listener already joins. UIDs are `<prefix>-<station>-drone-<id>`
/// (default prefix `sparrow-droneid`), operator/home points carry
/// `-op`/`-home` style suffixes with OP-/HOME- callsigns, the
/// receiver is `a-f-G-E-S`, link lines are `u-d-f`, deletes are
/// `t-x-d-d`. The `__droneid` detail element carries serial +
/// protocol. Wi-Fi SSID-only detections carry the RECEIVER's
/// position, not the drone's — refused here, never plotted as a
/// drone. Disposition affiliation (a-h- etc.) is operator opinion,
/// not sensor truth, and is never rendered as a threat call.
/// Listen-only: Outride never calls the Sparrow Agent/API and
/// nothing here touches any transmit/deauth component.
({AryaSource source, CooperativeKind kind, String? serial})?
    classifySparrow({
  required String uid,
  required String callsign,
  required String type,
  required String uidPrefix,
  Map<String, String>? droneIdAttrs,
}) {
  if (uidPrefix.isEmpty || !uid.startsWith('$uidPrefix-')) return null;
  if (type == 'u-d-f') return null; // link line duplicates points
  final protocol = (droneIdAttrs?['protocol'] ?? '').toLowerCase();
  if (protocol == 'wifi_ssid') return null;
  final serialRaw = (droneIdAttrs?['serial'] ?? '').trim().toUpperCase();
  final serial = serialRaw.isEmpty ||
          serialRaw.length > 64 ||
          serialRaw == 'UNKNOWN' ||
          serialRaw == 'RID SOURCE'
      ? null
      : serialRaw;
  final source = protocol == 'dji_proprietary'
      ? AryaSource.droneId
      : AryaSource.remoteId;
  final cs = callsign.toUpperCase();
  if (type == 'a-f-G-E-S' || uid.endsWith('-sensor')) {
    return (source: source, kind: CooperativeKind.receiver, serial: serial);
  }
  if (cs.startsWith('OP-') || uid.endsWith('-op')) {
    return (source: source, kind: CooperativeKind.operator, serial: serial);
  }
  if (cs.startsWith('HOME-') || uid.endsWith('-home')) {
    return (source: source, kind: CooperativeKind.home, serial: serial);
  }
  final parts = type.split('-');
  final dimension = parts.length >= 3 ? parts[2] : '';
  if (dimension != 'A') return null;
  return (source: source, kind: CooperativeKind.drone, serial: serial);
}
