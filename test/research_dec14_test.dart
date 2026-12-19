import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/research_dec14.dart';

void main() {
  group('mixed-cycle RSS audit (Janssens Data 2026)', () {
    const audit = RssFrameAudit(cycleDuration: Duration(seconds: 10));
    final t0 = DateTime.utc(2026, 12, 14, 12);

    test('simultaneous frame passes', () {
      final r = audit.audit(
        assembledAt: t0.add(const Duration(seconds: 2)),
        frame: [
          RssLinkSample(linkId: 'a', sampledAt: t0, rssiDbm: -60),
          RssLinkSample(
              linkId: 'b',
              sampledAt: t0.add(const Duration(seconds: 1)),
              rssiDbm: -62),
        ],
      );
      expect(r.passes, isTrue);
      expect(r.staleLinkIds, isEmpty);
    });

    test('mixed-cycle frame is flagged with stale link named', () {
      // Lower IDs current cycle, higher IDs previous cycle — the
      // exact Janssens buffered-matrix defect.
      final r = audit.audit(
        assembledAt: t0.add(const Duration(seconds: 25)),
        frame: [
          RssLinkSample(
              linkId: 'node1',
              sampledAt: t0.add(const Duration(seconds: 20)),
              rssiDbm: -60),
          RssLinkSample(linkId: 'node9', sampledAt: t0, rssiDbm: -70),
        ],
      );
      expect(r.mixedCycle, isTrue);
      expect(r.passes, isFalse);
      expect(r.staleLinkIds, contains('node9'));
      expect(r.ageSpread, const Duration(seconds: 20));
    });

    test('empty frame is not mixed', () {
      final r = audit.audit(frame: const [], assembledAt: t0);
      expect(r.mixedCycle, isFalse);
    });
  });

  group('emission bench scoring (Dalkic Preprints 202612.0866)', () {
    test('layers scored separately; busy-AP shortcut fails the bar', () {
      final obs = <EmissionObservation>[
        // E1 identity: perfect recall, clean soak.
        for (var i = 0; i < 10; i++)
          const EmissionObservation(
              layer: EmissionLayer.e1Identity,
              targetPresent: true,
              cued: true),
        for (var i = 0; i < 20; i++)
          const EmissionObservation(
              layer: EmissionLayer.e1Identity,
              targetPresent: false,
              cued: false,
              busyApSoak: true),
        // E4 PHY: good recall but busy AP falsely cued 66% — the
        // paper's "busy Wi-Fi means drone" shortcut.
        for (var i = 0; i < 10; i++)
          const EmissionObservation(
              layer: EmissionLayer.e4Phy, targetPresent: true, cued: true),
        for (var i = 0; i < 100; i++)
          EmissionObservation(
              layer: EmissionLayer.e4Phy,
              targetPresent: false,
              cued: i < 66,
              busyApSoak: true),
      ];
      final scores =
          const EmissionBenchScorer().score(observations: obs, negativeSoakHours: 10);
      expect(scores[EmissionLayer.e1Identity]!.passes, isTrue);
      expect(scores[EmissionLayer.e4Phy]!.busyApFalseLabelRate,
          closeTo(0.66, 0.001));
      expect(scores[EmissionLayer.e4Phy]!.passes, isFalse);
      // Unobserved layer reports zero recall, does not pass silently.
      expect(scores[EmissionLayer.e2TrafficTiming]!.recall, 0);
      expect(scores[EmissionLayer.e2TrafficTiming]!.passes, isFalse);
    });
  });

  group('cross-link consistency guard (Kortz arXiv:2611.32386)', () {
    const guard = CrossLinkGuard();

    test('single-link-only never supports high confidence', () {
      // Bench pass bar: 0/>=100 single-link injections reach authority.
      for (var i = 0; i < 100; i++) {
        final links = [
          DisturbedLink(linkId: 'l$i', geometryConsistent: true),
        ];
        expect(guard.evaluate(links), CrossLinkVerdict.singleLinkOnly);
        expect(guard.maySupportHighConfidence(links), isFalse);
      }
    });

    test('same-group links are not separated', () {
      final links = [
        const DisturbedLink(
            linkId: 'a', geometryConsistent: true, separationGroup: 'pair1'),
        const DisturbedLink(
            linkId: 'b', geometryConsistent: true, separationGroup: 'pair1'),
      ];
      expect(guard.maySupportHighConfidence(links), isFalse);
    });

    test('two separated consistent links may support high confidence', () {
      final links = [
        const DisturbedLink(linkId: 'a', geometryConsistent: true),
        const DisturbedLink(linkId: 'b', geometryConsistent: true),
      ];
      expect(guard.evaluate(links), CrossLinkVerdict.consistent);
      expect(guard.maySupportHighConfidence(links), isTrue);
    });

    test('separated but geometry-inconsistent flags possible spoof', () {
      final links = [
        const DisturbedLink(linkId: 'a', geometryConsistent: true),
        const DisturbedLink(linkId: 'b', geometryConsistent: false),
      ];
      expect(guard.evaluate(links), CrossLinkVerdict.inconsistent);
      expect(guard.maySupportHighConfidence(links), isFalse);
    });
  });

  group('review regressions: invalid inputs never pass', () {
    test('emission scorer fails with no soak', () {
      final obs = [
        for (var i = 0; i < 10; i++)
          const EmissionObservation(
              layer: EmissionLayer.e1Identity,
              targetPresent: true,
              cued: true),
        for (var i = 0; i < 100; i++)
          const EmissionObservation(
              layer: EmissionLayer.e1Identity,
              targetPresent: false,
              cued: true),
      ];
      final sc = const EmissionBenchScorer()
          .score(observations: obs, negativeSoakHours: 0);
      expect(sc[EmissionLayer.e1Identity]!.passes, isFalse);
      expect(sc[EmissionLayer.e1Identity]!.mayCueAlone, isFalse);
    });

    test('guard floor cannot be configured below 2', () {
      const g = CrossLinkGuard(minSeparatedLinks: 1);
      expect(
          g.maySupportHighConfidence(
              [const DisturbedLink(linkId: 'a', geometryConsistent: true)]),
          isFalse);
      const g0 = CrossLinkGuard(minSeparatedLinks: 0);
      expect(
          g0.evaluate(
              [const DisturbedLink(linkId: 'a', geometryConsistent: false)]),
          CrossLinkVerdict.singleLinkOnly);
    });

    test('duplicate link IDs cannot manufacture separation', () {
      const g = CrossLinkGuard();
      final links = [
        const DisturbedLink(
            linkId: 'a', geometryConsistent: true, separationGroup: 'g1'),
        const DisturbedLink(
            linkId: 'a', geometryConsistent: true, separationGroup: 'g2'),
      ];
      expect(g.maySupportHighConfidence(links), isFalse);
      expect(g.evaluate(const []), CrossLinkVerdict.none);
    });

    test('RSS duplicate keeps oldest; future sample throws; empty fails',
        () {
      const audit = RssFrameAudit(cycleDuration: Duration(seconds: 10));
      final t0 = DateTime.utc(2026, 12, 14, 12);
      final r = audit.audit(
        assembledAt: t0.add(const Duration(seconds: 25)),
        frame: [
          RssLinkSample(linkId: 'node9', sampledAt: t0, rssiDbm: -70),
          RssLinkSample(
              linkId: 'node9',
              sampledAt: t0.add(const Duration(seconds: 24)),
              rssiDbm: -60),
        ],
      );
      expect(r.staleLinkIds, contains('node9'));
      expect(r.passes, isFalse);
      expect(
          () => audit.audit(assembledAt: t0, frame: [
                RssLinkSample(
                    linkId: 'x',
                    sampledAt: t0.add(const Duration(seconds: 100)),
                    rssiDbm: -60),
              ]),
          throwsArgumentError);
      expect(audit.audit(frame: const [], assembledAt: t0).passes, isFalse);
    });
  });

  test('BFI EMCON note states paper-only defense', () {
    expect(bfiEmconNote, contains('paper-only'));
    expect(bfiEmconNote, contains('NDSS 2025'));
    expect(kResearchDec14Enabled, isFalse);
  });
}
