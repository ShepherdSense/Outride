/// Tests for [TrackingMapPainter.shouldRepaint] (v0.31.1 perf fix)
/// and [HeatSmoother.settling].
///
/// Regression: the painter used to repaint unconditionally
/// (`shouldRepaint => true`), so the 4x/second poll-tick AppState
/// notifications redrew the whole field canvas even when nothing
/// visual had changed — the choppy/sluggish Windows feel. The fix
/// compares every field paint() reads by value; these tests pin
/// that contract, including the two traps: the solver hands the
/// painter fresh lists every tick (identity must NOT force a
/// repaint) and [TrackEstimate.timestamp] changes on every solve
/// (it must NOT force a repaint either).
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/tracking.dart';
import 'package:outride/screens/tracking.dart';
import 'package:outride/services/tracker.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/utils/field_map_transform.dart';

TrackingMapPainter _base({
  FieldMapTransform? transform,
  List<NodePosition>? nodes,
  Set<String>? disturbedPairs,
  DefendedPoint? defended,
  TrackEstimate? track,
  List<ShadowCell>? shadow,
  List<RtiCell>? rti,
  Map<String, NodeHealthStatus>? nodeHealth,
  bool showShadow = true,
  bool showRti = true,
  bool showHealth = false,
  HeatSmoother? shadowSmoother,
  HeatSmoother? rtiSmoother,
  ({double x, double y})? operatorPos,
  double? operatorAccuracyM,
  bool operatorLive = false,
}) {
  return TrackingMapPainter(
    transform:
        transform ?? FieldMapTransform(scale: 2.0, ox: 100, oy: 100),
    nodes: nodes ??
        [
          NodePosition(nodeId: 'A', x: 0, y: 0),
          NodePosition(nodeId: 'B', x: 40, y: 0),
        ],
    disturbedPairs: disturbedPairs ?? const {},
    defended: defended ?? DefendedPoint(x: 20, y: 20),
    track: track,
    shadow: shadow ?? const [],
    showShadow: showShadow,
    shadowSmoother: shadowSmoother,
    rti: rti ?? const [],
    showRti: showRti,
    rtiSmoother: rtiSmoother,
    showHealth: showHealth,
    nodeHealth: nodeHealth ?? const {},
    operatorPos: operatorPos,
    operatorAccuracyM: operatorAccuracyM,
    operatorLive: operatorLive,
  );
}

TrackEstimate _track({double x = 10, double y = 10, double? headingDeg}) {
  return TrackEstimate(
    timestamp: DateTime(2026, 12, 1, 14, 0, 0),
    x: x,
    y: y,
    headingDeg: headingDeg,
    sizeClass: 'M',
    typeGuess: 'test',
    typeConfidence: 0.3,
    linksUsed: 2,
    relation: 'UNKNOWN',
  );
}

void main() {
  group('TrackingMapPainter.shouldRepaint', () {
    test('identical values do not repaint — even with fresh lists', () {
      final old = _base(
        shadow: const [ShadowCell(x: 1, y: 2, v: 0.5)],
        rti: const [RtiCell(x: 3, y: 4, v: 0.7)],
        track: _track(),
      );
      // Fresh list objects, same values: the solver reallocates
      // every tick, so identity must never force a repaint.
      final current = _base(
        shadow: const [ShadowCell(x: 1, y: 2, v: 0.5)],
        rti: const [RtiCell(x: 3, y: 4, v: 0.7)],
        track: _track(),
      );
      expect(current.shouldRepaint(old), isFalse);
    });

    test('track timestamp alone does not repaint', () {
      final old = _base(track: _track());
      final moved = _track();
      final current = _base(
        track: TrackEstimate(
          timestamp: DateTime(2026, 12, 1, 14, 0, 1),
          x: moved.x,
          y: moved.y,
          headingDeg: moved.headingDeg,
          sizeClass: moved.sizeClass,
          typeGuess: moved.typeGuess,
          typeConfidence: moved.typeConfidence,
          linksUsed: moved.linksUsed,
          relation: moved.relation,
        ),
      );
      expect(current.shouldRepaint(old), isFalse);
    });

    test('track position or heading change repaints', () {
      final old = _base(track: _track());
      expect(_base(track: _track(x: 11)).shouldRepaint(old), isTrue);
      expect(_base(track: _track(y: 12)).shouldRepaint(old), isTrue);
      expect(
          _base(track: _track(headingDeg: 90)).shouldRepaint(old),
          isTrue);
      expect(_base(track: null).shouldRepaint(old), isTrue);
    });

    test('node move, callsign, or height change repaints', () {
      final old = _base();
      final moved = [
        NodePosition(nodeId: 'A', x: 1, y: 0),
        NodePosition(nodeId: 'B', x: 40, y: 0),
      ];
      expect(_base(nodes: moved).shouldRepaint(old), isTrue);
      final renamed = [
        NodePosition(nodeId: 'A', x: 0, y: 0, callsign: 'RAPTOR-1'),
        NodePosition(nodeId: 'B', x: 40, y: 0),
      ];
      expect(_base(nodes: renamed).shouldRepaint(old), isTrue);
      final raised = [
        NodePosition(nodeId: 'A', x: 0, y: 0, height: 5),
        NodePosition(nodeId: 'B', x: 40, y: 0),
      ];
      expect(_base(nodes: raised).shouldRepaint(old), isTrue);
      // Same values, fresh objects: no repaint.
      final same = [
        NodePosition(nodeId: 'A', x: 0, y: 0),
        NodePosition(nodeId: 'B', x: 40, y: 0),
      ];
      expect(_base(nodes: same).shouldRepaint(old), isFalse);
    });

    test('shadow / rti value change repaints, same values do not', () {
      final old = _base(
        shadow: const [ShadowCell(x: 1, y: 2, v: 0.5)],
        rti: const [RtiCell(x: 3, y: 4, v: 0.7)],
      );
      expect(
          _base(shadow: const [ShadowCell(x: 1, y: 2, v: 0.6)])
              .shouldRepaint(old),
          isTrue);
      expect(
          _base(rti: const [RtiCell(x: 3, y: 4, v: 0.8)])
              .shouldRepaint(old),
          isTrue);
      expect(
          _base(
            shadow: const [ShadowCell(x: 1, y: 2, v: 0.5)],
            rti: const [RtiCell(x: 3, y: 4, v: 0.7)],
          ).shouldRepaint(old),
          isFalse);
    });

    test('transform, defended point, and pairs changes repaint', () {
      final old = _base();
      expect(
          _base(
            transform: FieldMapTransform(scale: 2.5, ox: 100, oy: 100),
          ).shouldRepaint(old),
          isTrue);
      expect(_base(defended: DefendedPoint(x: 21, y: 20))
          .shouldRepaint(old), isTrue);
      expect(_base(disturbedPairs: const {'A|B'}).shouldRepaint(old),
          isTrue);
    });

    test('toggles, health, and operator marker changes repaint', () {
      final old = _base();
      expect(_base(showShadow: false).shouldRepaint(old), isTrue);
      expect(_base(showRti: false).shouldRepaint(old), isTrue);
      expect(_base(showHealth: true).shouldRepaint(old), isTrue);
      expect(
          _base(
            showHealth: true,
            nodeHealth: const {'A': NodeHealthStatus.ok},
          ).shouldRepaint(old),
          isTrue);
      expect(
          _base(operatorPos: (x: 5, y: 5)).shouldRepaint(old), isTrue);
      expect(_base(operatorAccuracyM: 3.0).shouldRepaint(old), isTrue);
      expect(_base(operatorLive: true).shouldRepaint(old), isTrue);
    });

    test('settling smoother forces a repaint until it settles', () {
      final smoother = HeatSmoother();
      smoother.smooth(const [(x: 10.0, y: 10.0, v: 1.0)]);
      final old = _base(shadowSmoother: smoother);
      final current = _base(shadowSmoother: smoother);
      // Inputs identical, but the fade is still easing in.
      expect(current.shouldRepaint(old), isTrue);
      // Drive the fade to its target: it must eventually settle
      // and stop forcing repaints.
      for (var i = 0; i < 30; i++) {
        smoother.smooth(const [(x: 10.0, y: 10.0, v: 1.0)]);
      }
      expect(smoother.settling, isFalse);
      expect(_base(shadowSmoother: smoother).shouldRepaint(old),
          isFalse);
    });
  });

  group('HeatSmoother.settling', () {
    test('fresh smoother is settled', () {
      expect(HeatSmoother().settling, isFalse);
    });

    test('easing toward a new target is settling, then settles', () {
      final s = HeatSmoother();
      s.smooth(const [(x: 0.0, y: 0.0, v: 1.0)]);
      expect(s.settling, isTrue);
      for (var i = 0; i < 30; i++) {
        s.smooth(const [(x: 0.0, y: 0.0, v: 1.0)]);
      }
      expect(s.settling, isFalse);
    });

    test('a ghost cell fading out is settling until it is gone', () {
      final s = HeatSmoother();
      for (var i = 0; i < 30; i++) {
        s.smooth(const [(x: 0.0, y: 0.0, v: 1.0)]);
      }
      expect(s.settling, isFalse);
      s.smooth(const []);
      expect(s.settling, isTrue);
      for (var i = 0; i < 30; i++) {
        s.smooth(const []);
      }
      expect(s.settling, isFalse);
    });
  });
}
