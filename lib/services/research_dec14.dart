/// Dec 14, 2026 research-sweep items — EXPERIMENTAL, MEASURE/DOCUMENT.
///
/// Defensive-only, corroboration-only. Nothing here grants detection
/// authority: the RF tripwire stays the detection authority, and the
/// cross-link guard below only ever *withholds* high confidence.
///
/// 1. Mixed-cycle RSS audit (Janssens et al., Data 2026, 11(1), 21):
///    buffered per-node RSS can silently mix measurement cycles in one
///    frame. [RssFrameAudit] bounds/reports per-link age and flags
///    stale links. Pass bar: max age spread within a frame ≤ 1 cycle.
/// 2. Emission/Remote-ID bench scoring (Dalkıç, Preprints 202612.0866):
///    score E1 identity / E2 traffic-timing / E4 PHY layers separately,
///    with a busy-AP negative soak (the paper's shortcut failure:
///    "busy Wi-Fi means drone"). Identity alone never cues authority.
/// 3. Cross-link consistency (Kortz et al., arXiv:2611.32386, body
///    UNREAD — threat awareness only): a single-link-only disturbance
///    must never reach tripwire authority; high confidence needs ≥2
///    spatially separated, geometry-consistent links.
/// 4. BFI EMCON/vendor note (Xiao et al., NDSS 2025): plaintext
///    beamforming feedback leaks occupancy; AP-side obfuscation is
///    paper-only, no fielded product. See [bfiEmconNote].
library;

/// Inert/unwired: no live caller references this module, so nothing
/// here affects detection today. This flag records that state; it is
/// not a runtime gate. Wire-up must add its own opt-in.
const bool kResearchDec14Enabled = false;

// ---------------------------------------------------------------------
// 1. Mixed-cycle RSS frame audit
// ---------------------------------------------------------------------

/// One RSS value entering a frame, with its own sample timestamp.
class RssLinkSample {
  const RssLinkSample({
    required this.linkId,
    required this.sampledAt,
    required this.rssiDbm,
  });

  final String linkId;
  final DateTime sampledAt;
  final double rssiDbm;
}

/// Audit result for one assembled RSS frame.
class RssFrameAuditResult {
  const RssFrameAuditResult({
    required this.ages,
    required this.maxAge,
    required this.ageSpread,
    required this.staleLinkIds,
    required this.mixedCycle,
  });

  /// Per-link age at frame assembly time.
  final Map<String, Duration> ages;

  /// Age of the oldest link in the frame.
  final Duration maxAge;

  /// Newest-to-oldest spread. The Janssens defect shows up here:
  /// lower node IDs from the current cycle, higher IDs from the last.
  final Duration ageSpread;

  /// Links older than one measurement cycle at assembly.
  final List<String> staleLinkIds;

  /// True when the frame silently mixes cycles (spread > 1 cycle or
  /// any stale link). Such a frame must be flagged, not trusted as a
  /// simultaneous snapshot.
  final bool mixedCycle;

  /// Lane-doc pass bar: max age spread within a frame ≤ 1 cycle and
  /// no stale links.
  bool get passes => ages.isNotEmpty && !mixedCycle;
}

class RssFrameAudit {
  const RssFrameAudit({required this.cycleDuration});

  /// One measurement cycle of the mesh schedule.
  final Duration cycleDuration;

  RssFrameAuditResult audit({
    required List<RssLinkSample> frame,
    required DateTime assembledAt,
  }) {
    if (cycleDuration <= Duration.zero) {
      throw ArgumentError.value(cycleDuration, 'cycleDuration');
    }
    final ages = <String, Duration>{};
    for (final s in frame) {
      final age = assembledAt.difference(s.sampledAt);
      if (age.isNegative) {
        throw ArgumentError('sample from the future: ${s.linkId}');
      }
      // Duplicate link IDs: keep the OLDEST sample so a fresh
      // duplicate cannot hide a stale link.
      final prev = ages[s.linkId];
      if (prev == null || age > prev) ages[s.linkId] = age;
    }
    if (ages.isEmpty) {
      return const RssFrameAuditResult(
        ages: {},
        maxAge: Duration.zero,
        ageSpread: Duration.zero,
        staleLinkIds: [],
        mixedCycle: false,
      );
    }
    final values = ages.values.toList()..sort();
    final spread = values.last - values.first;
    final stale = [
      for (final e in ages.entries)
        if (e.value > cycleDuration) e.key,
    ]..sort();
    return RssFrameAuditResult(
      ages: Map.unmodifiable(ages),
      maxAge: values.last,
      ageSpread: spread,
      staleLinkIds: List.unmodifiable(stale),
      mixedCycle: spread > cycleDuration || stale.isNotEmpty,
    );
  }
}

// ---------------------------------------------------------------------
// 2. Emission / Remote-ID bench scoring (layers scored separately)
// ---------------------------------------------------------------------

/// Corroboration layers from Dalkıç. E3 (space–time) is omitted: the
/// lane doc scores E1/E2/E4. No layer is an authority; E1 identity
/// alone must never cue anything by itself in Outride.
enum EmissionLayer { e1Identity, e2TrafficTiming, e4Phy }

/// One bench observation for one layer.
class EmissionObservation {
  const EmissionObservation({
    required this.layer,
    required this.targetPresent,
    required this.cued,
    this.busyApSoak = false,
  });

  final EmissionLayer layer;

  /// Ground truth: a target emission was present.
  final bool targetPresent;

  /// The layer produced a corroboration cue.
  final bool cued;

  /// Negative-soak condition: busy AP / phone video / hotspot, no
  /// target. The paper predicts the shortcut failure here.
  final bool busyApSoak;
}

/// Per-layer score. Recording/window separation is the caller's job;
/// this keeps layers from hiding behind a fused number.
class EmissionLayerScore {
  const EmissionLayerScore({
    required this.layer,
    required this.recall,
    required this.falseCuesPerHour,
    required this.busyApFalseLabelRate,
    required this.presentCount,
    required this.busyApCount,
    required this.soakHours,
  });

  final EmissionLayer layer;

  /// Cues / target-present observations (0 when none observed).
  final double recall;

  /// False cues normalized by negative-soak hours.
  final double falseCuesPerHour;

  /// Fraction of busy-AP soak observations falsely cued.
  final double busyApFalseLabelRate;
  final int presentCount;
  final int busyApCount;
  final double soakHours;

  /// Identity (E1) never cues alone; no layer is an authority.
  bool get mayCueAlone => false;

  /// Lane-doc pass bar: ≥0.90 corroboration recall and ≤1 false
  /// cue/hr; kill if held-out AP false-label > 5%.
  bool get passes =>
      presentCount >= 10 &&
      busyApCount >= 20 &&
      soakHours > 0 &&
      recall >= 0.90 &&
      falseCuesPerHour <= 1.0 &&
      busyApFalseLabelRate <= 0.05;
}

class EmissionBenchScorer {
  const EmissionBenchScorer();

  Map<EmissionLayer, EmissionLayerScore> score({
    required List<EmissionObservation> observations,
    required double negativeSoakHours,
  }) {
    final out = <EmissionLayer, EmissionLayerScore>{};
    for (final layer in EmissionLayer.values) {
      final obs = observations.where((o) => o.layer == layer).toList();
      final present = obs.where((o) => o.targetPresent).toList();
      final absent = obs.where((o) => !o.targetPresent).toList();
      final busy = absent.where((o) => o.busyApSoak).toList();
      final recall = present.isEmpty
          ? 0.0
          : present.where((o) => o.cued).length / present.length;
      final falseCues = absent.where((o) => o.cued).length;
      out[layer] = EmissionLayerScore(
        layer: layer,
        recall: recall,
        // Missing soak is a failed bench, never a passing zero.
        falseCuesPerHour: negativeSoakHours <= 0
            ? double.infinity
            : falseCues / negativeSoakHours,
        busyApFalseLabelRate: busy.isEmpty
            ? 1.0
            : busy.where((o) => o.cued).length / busy.length,
        presentCount: present.length,
        busyApCount: busy.length,
        soakHours: negativeSoakHours,
      );
    }
    return Map.unmodifiable(out);
  }
}

// ---------------------------------------------------------------------
// 3. Cross-link consistency guard
// ---------------------------------------------------------------------

/// One disturbed link in a candidate event.
class DisturbedLink {
  const DisturbedLink({
    required this.linkId,
    required this.geometryConsistent,
    this.separationGroup = '',
  });

  final String linkId;

  /// Disturbance sign/timing consistent with a target crossing this
  /// link's geometry (not just "something changed").
  final bool geometryConsistent;

  /// Links sharing a group are NOT spatially separated (same node
  /// pair / same sightline). Empty group = its own group.
  final String separationGroup;

  String get group => separationGroup.isEmpty ? linkId : separationGroup;
}

enum CrossLinkVerdict {
  /// No disturbance at all — not a spoof indicator.
  none,

  /// ≥2 separated, geometry-consistent links: may support high
  /// confidence (tripwire still decides).
  consistent,

  /// Single-link-only (or single-group) disturbance: corroboration
  /// only, never tripwire authority. Log as possible-spoof indicator.
  singleLinkOnly,

  /// Multiple links disturbed but geometry disagrees: possible-spoof
  /// indicator, corroboration only.
  inconsistent,
}

class CrossLinkGuard {
  const CrossLinkGuard({int minSeparatedLinks = 2})
      : minSeparatedLinks = minSeparatedLinks < 2 ? 2 : minSeparatedLinks;

  /// Floored at 2: the single-link invariant is not configurable away.
  final int minSeparatedLinks;

  /// True when separated links disagree on geometry — log as a
  /// possible-spoof indicator even if the verdict is consistent.
  bool hasDisagreement(List<DisturbedLink> disturbed) {
    final byId = {for (final l in disturbed) l.linkId: l};
    final groups = {for (final l in byId.values) l.group};
    return groups.length >= 2 &&
        byId.values.any((l) => !l.geometryConsistent);
  }

  CrossLinkVerdict evaluate(List<DisturbedLink> disturbedIn) {
    if (disturbedIn.isEmpty) return CrossLinkVerdict.none;
    // Dedupe by linkId: one physical link cannot manufacture
    // separation by appearing in two groups. Inconsistent wins.
    final byId = <String, DisturbedLink>{};
    for (final l in disturbedIn) {
      final prev = byId[l.linkId];
      if (prev == null || (prev.geometryConsistent && !l.geometryConsistent)) {
        byId[l.linkId] = l;
      }
    }
    final disturbed = byId.values.toList();
    final consistentGroups = <String>{
      for (final l in disturbed)
        if (l.geometryConsistent) l.group,
    };
    if (consistentGroups.length >= minSeparatedLinks) {
      // Any disturbed-but-inconsistent link alongside still flags
      // disagreement for the log, but consistent separated links
      // carry the verdict.
      return CrossLinkVerdict.consistent;
    }
    final allGroups = {for (final l in disturbed) l.group};
    if (allGroups.length >= minSeparatedLinks) {
      return CrossLinkVerdict.inconsistent;
    }
    return CrossLinkVerdict.singleLinkOnly;
  }

  /// Only [CrossLinkVerdict.consistent] may support high confidence.
  bool maySupportHighConfidence(List<DisturbedLink> disturbed) =>
      evaluate(disturbed) == CrossLinkVerdict.consistent;
}

// ---------------------------------------------------------------------
// 4. BFI EMCON / vendor note (DOCUMENT)
// ---------------------------------------------------------------------

/// Xiao et al., NDSS 2025 ("Lend Me Your Beam"), read in full
/// 2026-12-14. Plaintext beamforming feedback (BFI) from unmodified
/// 802.11ac/ax clients leaks moving AND stationary occupancy to a
/// passive single-antenna sniffer: TPR 82.7% / TNR 96.7%, ~88.3%
/// balanced accuracy at 20 m through a wall. Encryption and MAC
/// randomisation do not stop it — BFI is plaintext by design.
///
/// Defense status: AP-side spatial-temporal obfuscation exists ON
/// PAPER ONLY (attack accuracy 89.7% → ~51% in the authors'
/// evaluation; comms impact simulation-only). No fielded product
/// implements it. Do not claim otherwise.
///
/// EMCON/vendor actions:
/// - Minimise friendly BFI-emitting Wi-Fi near a dismounted team;
///   prefer wired, or disable beamforming where the mission allows.
/// - Procurement question for any military Wi-Fi buy: "Does your AP
///   obfuscate beamforming feedback, or can BFI be disabled?"
const String bfiEmconNote =
    'Friendly Wi-Fi leaks occupancy through plaintext beamforming '
    'feedback (BFI), including stationary occupants, to a passive '
    'sniffer at ~20 m through walls (Xiao et al., NDSS 2025). '
    'Encryption/MAC randomisation do not stop it. AP-side BFI '
    'obfuscation is paper-only — no fielded product. Minimise '
    'BFI-emitting Wi-Fi near the team; ask vendors whether BFI can '
    'be obfuscated or disabled.';
