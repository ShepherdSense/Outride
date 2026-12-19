/// Data models for the Outride tripwire.
///
/// Honest-units note: Silvus reports signal metrics in radio-internal units
/// (e.g. an SNR of "96" is not dB). Absolute values are therefore meaningless;
/// only *deviations from a rolling baseline* are used. Every user-facing
/// number derived from them is an estimate.
library;

/// One timestamped reading for a single link direction (node A -> node B).
class LinkSample {
  final DateTime timestamp;
  final String fromNode;
  final String toNode;

  /// Radio-internal SNR units. Estimate; use deltas, not absolutes.
  final double? snr;

  /// Received RSSI in dBm (Meshtastic `MeshPacket.rx_rssi`, field
  /// 12 — NOT field 9, which is hop_limit). Null when the driver
  /// did not report one. Estimate; use deltas, not absolutes.
  final double? rssi;

  /// True when this sample arrived on an authenticated channel
  /// (AEAD — the AES-CCM tag authenticates every packet — or
  /// STRICT signing without AEAD, per the locked mesh config).
  /// Default false = UNTRUSTED fusion input: corroborate/upgrade,
  /// never veto — and Meshtastic samples never veto a Silvus tripwire.
  final bool authenticated;

  /// Link-adaptation MCS index, if reported.
  final int? mcs;

  /// Per-chain values from $pcns (chain RSSI / noise-ish, radio units).
  final List<double> pcns;

  final double? noiseFrom;
  final double? noiseTo;

  /// Deviation from baseline in the *expected* direction, radio units
  /// (baseline−snr on anti-fade links, snr−baseline on deep-fade links,
  /// larger of the two on intermediate links — see Tripwire). Estimate;
  /// use deltas, not absolutes.
  final double dip;

  /// Direction-split Δr (first-class, per the RTI imaging spec): RSS
  /// *decrease* magnitude = max(0, baseline − snr), radio units.
  /// Always ≥ 0. The dip-side measurement vector p⁻ is built from this,
  /// never folded into |Δr| first — folding lets a rise and a dip on
  /// the same pixel cancel or double-count.
  final double deltaDown;

  /// Direction-split Δr: RSS *increase* magnitude = max(0, snr − baseline),
  /// radio units. Always ≥ 0. Feeds the rise-side vector p⁺.
  final double deltaUp;

  /// This link's fade level F_l (baseline median vs network median of
  /// link medians, radio units; positive = anti-fade, negative =
  /// deep fade). Estimate; drives the imaging ellipse sizing.
  final double fadeLevel;

  /// Rolling median baseline the dip is measured against. Estimate.
  final double baseline;

  /// Dip depth at which THIS link counts as disturbed. The tripwire sets
  /// it per link from the link's own noise (see [TripwireConfig.adaptive]);
  /// NaN on raw samples that haven't been through the tripwire yet.
  final double threshold;

  /// Bearing in degrees (0–360), when this sample comes from a
  /// direction-finding driver (KrakenSDR). Null otherwise. A bearing is
  /// not a position — one station gives direction only.
  final double? bearingDeg;

  const LinkSample({
    required this.timestamp,
    required this.fromNode,
    required this.toNode,
    this.snr,
    this.rssi,
    this.authenticated = false,
    this.mcs,
    this.pcns = const [],
    this.noiseFrom,
    this.noiseTo,
    this.dip = 0.0,
    this.deltaDown = 0.0,
    this.deltaUp = 0.0,
    this.fadeLevel = 0.0,
    this.baseline = double.nan,
    this.threshold = double.nan,
    this.bearingDeg,
  });

  String get linkKey => '$fromNode → $toNode';

  String get snrLabel => snr == null ? '—' : '${snr!.toStringAsFixed(0)} (est.)';
  String get dipLabel => '${dip >= 0 ? '-' : '+'}${dip.abs().toStringAsFixed(0)} (est.)';

  /// This link's own threshold, or [fallback] when none was attached.
  double effectiveThreshold(double fallback) =>
      threshold.isNaN ? fallback : threshold;

  /// True when the dip is at/above this link's own threshold.
  bool isDisturbed(double fallback) => dip >= effectiveThreshold(fallback);

  LinkSample copyWith(
          {double? dip,
          double? deltaDown,
          double? deltaUp,
          double? fadeLevel,
          double? baseline,
          double? threshold,
          double? bearingDeg,
          double? rssi,
          bool? authenticated}) =>
      LinkSample(
        timestamp: timestamp,
        fromNode: fromNode,
        toNode: toNode,
        snr: snr,
        rssi: rssi ?? this.rssi,
        authenticated: authenticated ?? this.authenticated,
        mcs: mcs,
        pcns: pcns,
        noiseFrom: noiseFrom,
        noiseTo: noiseTo,
        dip: dip ?? this.dip,
        deltaDown: deltaDown ?? this.deltaDown,
        deltaUp: deltaUp ?? this.deltaUp,
        fadeLevel: fadeLevel ?? this.fadeLevel,
        baseline: baseline ?? this.baseline,
        threshold: threshold ?? this.threshold,
        bearingDeg: bearingDeg ?? this.bearingDeg,
      );
}

/// A confirmed link-crossing event emitted by the tripwire.
class CrossingEvent {
  final DateTime timestamp;
  final String linkKey;

  /// Peak dip depth during the disturbance, radio units. Estimate.
  final double dipDepth;

  /// How long the disturbance lasted, seconds. Estimate.
  final double durationSecs;

  /// Crude heuristic size class from dip depth: 'S', 'M' or 'L'.
  /// Estimate only — not identification.
  final String sizeEstimate;

  /// Direction of the disturbance: 'dip' (signal fell) or 'rise'
  /// (signal rose — the expected sign on deep-fade links).
  final String direction;

  /// True when the variance (VRTI) channel fired during this episode —
  /// motion raised RSS variance even though the mean barely moved.
  final bool viaVariance;

  /// Embedded-classifier label (PASSING / LINGERING / INTERFERENCE /
  /// FAULT) with confidence. Null when the model wasn't available.
  /// Heuristic estimate — trained on synthetic data, not an ID.
  final String? aiLabel;
  final double? aiConfidence;

  /// ML drone-type guess (FIXED_WING / ONE_WAY_ATTACK / SMALL_ROTOR /
  /// UNKNOWN) with confidence. Null when the model wasn't available.
  /// Heuristic estimate — trained on synthetic data, not an ID.
  final String? droneType;
  final double? droneTypeConfidence;

  /// ML noise-filter output: P(noise) for this event. Null when the
  /// model wasn't available. >= 0.50 flags the event likely-noise
  /// (displayed, and ML upgrade weight withheld — the alert itself
  /// is never dropped and confidence never lowered).
  final double? noiseScore;

  const CrossingEvent({
    required this.timestamp,
    required this.linkKey,
    required this.dipDepth,
    required this.durationSecs,
    required this.sizeEstimate,
    this.direction = 'dip',
    this.viaVariance = false,
    this.aiLabel,
    this.aiConfidence,
    this.droneType,
    this.droneTypeConfidence,
    this.noiseScore,
  });

  CrossingEvent copyWith({
    String? aiLabel,
    double? aiConfidence,
    String? direction,
    bool? viaVariance,
    double? dipDepth,
    double? durationSecs,
    String? sizeEstimate,
    String? droneType,
    double? droneTypeConfidence,
    double? noiseScore,
  }) =>
      CrossingEvent(
        timestamp: timestamp,
        linkKey: linkKey,
        dipDepth: dipDepth ?? this.dipDepth,
        durationSecs: durationSecs ?? this.durationSecs,
        sizeEstimate: sizeEstimate ?? this.sizeEstimate,
        direction: direction ?? this.direction,
        viaVariance: viaVariance ?? this.viaVariance,
        aiLabel: aiLabel ?? this.aiLabel,
        aiConfidence: aiConfidence ?? this.aiConfidence,
        droneType: droneType ?? this.droneType,
        droneTypeConfidence: droneTypeConfidence ?? this.droneTypeConfidence,
        noiseScore: noiseScore ?? this.noiseScore,
      );

  /// True when the noise filter scored this event at/above the 0.50
  /// flag threshold (contract §3b).
  bool get likelyNoise => (noiseScore ?? 0) >= 0.50;

  String get sizeLabel => '$sizeEstimate (est.)';

  String get durationLabel => '${durationSecs.toStringAsFixed(1)}s (est.)';

  String get summary {
    final arrow = direction == 'rise' ? '+' : '-';
    final via = viaVariance ? ' · variance channel' : '';
    return 'Crossing (est.) · $linkKey · $arrow${dipDepth.toStringAsFixed(0)} (est.) · '
        'size $sizeLabel · lasted $durationLabel$via';
  }
}
