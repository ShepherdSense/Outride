/// Operator reference: computer / Android / iPhone GPS + heading
/// sent to Outride (and, by design, downlink to Fetch over LoRa)
/// so the radar has a real-world reference.
///
/// HONEST GEOMETRY — what this can and cannot do:
/// - Computer/phone GPS + ball GPS (both fresh fixes) gives a
///   REAL bearing/distance ball -> operator. That is geometry.
/// - Computer/phone heading alone does NOT orient the ball.
///   The ball has no magnetometer; after a throw its front
///   points wherever it landed. Heading is a reference arrow,
///   never a claim about the mmWave sector.
/// - Directionality for the sector comes only from a PLACEMENT
///   heading: operator places/aims the ball front on a known
///   heading (phone compass beside the ball, or computer
///   heading while aiming) and records ball_front_heading_deg.
///   Then front sector = that heading ±60°, LOW confidence,
///   and it is INVALID the moment the accel trips (ball moved)
///   or the reference goes stale. A thrown ball has no
///   placement heading unless it is re-aimed after landing.
///
/// Wire (UDP 49160 hub, same JSON later over LoRa downlink):
/// {"type":"operator_ref","source":"computer|android|iphone|manual",
///  "fix":true,"lat":35.0,"lon":-79.0,"heading_deg":90,
///  "ball_front_heading_deg":90,"accuracy_m":5,"t":<unix s>}
/// TRUE COMPASS REQUIRED (Jeremy, Dec 16): headings that
/// orient the radar are degrees TRUE. A magnetic heading is
/// converted only with an explicit declination_deg (east
/// positive: true = magnetic + declination); magnetic with
/// no declination never orients the sector. Legacy senders
/// with no heading_reference are assumed true (original wire
/// contract) and labelled as such by source.
/// Phone path: Android EUD running Outride can emit its own
/// GPS/compass as source=android; iPhone (no Outride build)
/// sends the same JSON from any UDP sender / companion bridge
/// on the same network, or via the computer LoRa gateway.
/// No phone position is ever fabricated: fix=false or stale
/// means no operator marker.
library;

class OperatorReference {
  const OperatorReference({
    required this.receivedAt,
    required this.source,
    required this.fix,
    this.lat,
    this.lon,
    this.headingDeg,
    this.ballFrontHeadingDeg,
    this.ballFrontHeadingAt,
    this.accuracyM,
  });

  final DateTime receivedAt;

  /// computer | android | iphone | manual (free-form, capped).
  final String source;
  final bool fix;
  final double? lat;
  final double? lon;

  /// Operator device heading, degrees true, 0..360.
  final double? headingDeg;

  /// Recorded ball-front heading at placement, degrees true.
  /// Only meaningful until the ball moves (accel trip).
  final double? ballFrontHeadingDeg;

  /// When the placement heading was recorded (sender clock).
  /// Accel trips after THIS invalidate it — a bridge refreshing
  /// the reference every 10 s must not resurrect a moved ball.
  final DateTime? ballFrontHeadingAt;
  final double? accuracyM;

  static const Duration maxAge = Duration(seconds: 60);

  bool isFreshAt(DateTime now) {
    final age = now.difference(receivedAt);
    return age <= maxAge && age >= const Duration(seconds: -60);
  }

  bool get hasPosition => fix && lat != null && lon != null;

  static double? _heading(Object? v) {
    if (v is! num || !v.isFinite) return null;
    return v.toDouble() % 360.0;
  }

  static OperatorReference? tryParseJson(Map<String, dynamic> j,
      {DateTime? now}) {
    if ('${j['type']}' != 'operator_ref') return null;
    final fix = j['fix'] == true;
    double? lat, lon;
    if (fix) {
      final la = j['lat'], lo = j['lon'];
      if (la is num && lo is num && la.isFinite && lo.isFinite) {
        if (la < -90 || la > 90 || lo < -180 || lo > 180) return null;
        if (la != 0 || lo != 0) {
          // null island = no fix
          lat = la.toDouble();
          lon = lo.toDouble();
        }
      }
    }
    final acc = j['accuracy_m'];
    var source = '${j['source'] ?? 'manual'}'.toLowerCase();
    if (source.length > 24) source = source.substring(0, 24);
    // True-compass conversion: explicit *_true_deg wins; else
    // magnetic + declination; else legacy assumed-true; else
    // magnetic without declination -> null (cannot orient).
    final decl = j['declination_deg'];
    final declDeg = decl is num && decl.isFinite && decl.abs() <= 180
        ? decl.toDouble()
        : null;
    // Strict reference: unknown values never assume true.
    // Missing reference is legacy-true only from computer/
    // manual senders; phone compasses are magnetic by nature,
    // so android/iphone without a reference cannot orient.
    final rawRef = j['heading_reference'];
    final reference = rawRef == null
        ? ((source == 'android' || source == 'iphone')
            ? 'unknown'
            : 'true')
        : '$rawRef'.trim().toLowerCase();
    double? trueHeading(Object? trueV, Object? v) {
      final t = _heading(trueV);
      if (t != null) return t;
      final h = _heading(v);
      if (h == null) return null;
      if (reference == 'magnetic') {
        return declDeg == null ? null : (h + declDeg) % 360.0;
      }
      if (reference != 'true') return null;
      return h;
    }

    return OperatorReference(
      receivedAt: now ?? DateTime.now(),
      source: source,
      fix: fix && lat != null,
      lat: lat,
      lon: lon,
      headingDeg: trueHeading(j['heading_true_deg'], j['heading_deg']),
      ballFrontHeadingDeg: trueHeading(
          j['ball_front_heading_true_deg'], j['ball_front_heading_deg']),
      ballFrontHeadingAt: j['ball_front_heading_at'] is num
          ? DateTime.fromMillisecondsSinceEpoch(
              ((j['ball_front_heading_at'] as num) * 1000).round())
          : null,
      accuracyM: acc is num && acc.isFinite && acc >= 0
          ? acc.toDouble().clamp(0, 10000)
          : null,
    );
  }

  String get label {
    final h = headingDeg == null
        ? 'heading unknown'
        : 'heading ${(headingDeg!.round() % 360).toString().padLeft(3, '0')}° TRUE';
    final pos = hasPosition ? 'GPS fix' : 'no GPS fix';
    return 'OPERATOR REF ($source): $pos · $h';
  }
}
