/// Merger wiring tests for the ML models (contract §3b/§4/§7).
///
/// - A type guess with class != UNKNOWN and confidence >= 0.60 adds a
///   `GatedCorroboration(sensorId: 'ml_drone_type', boost: 0.10)` whose
///   gateWeight is (conf − 0.60) / 0.40; the realised upgrade is <= 0.10
///   and confidence-gated (a 60% guess counts for nothing, a 100%
///   guess counts in full).
/// - When the event is flagged likely-noise, that contribution's
///   gateWeight is exactly 0: the upgrade is withheld.
/// - The merger is never subtractive: displayed >= base in every case.
/// - A flagged event still appears in the event list with its tripwire
///   data intact: the alert is never dropped.
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/models/link_sample.dart';
import 'package:outride/models/tracking.dart';
import 'package:outride/screens/events_list_screen.dart';
import 'package:outride/services/confidence_merger.dart';
import 'package:outride/services/drone_type_classifier.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

CrossingEvent _ev({
  DateTime? timestamp,
  String? droneType,
  double? droneTypeConfidence,
  double? noiseScore,
}) =>
    CrossingEvent(
      timestamp: timestamp ?? DateTime.utc(2026, 12, 9, 12, 0, 0),
      linkKey: 'nodeA → nodeB',
      dipDepth: 8.0,
      durationSecs: 2.0,
      sizeEstimate: 'M',
      droneType: droneType,
      droneTypeConfidence: droneTypeConfidence,
      noiseScore: noiseScore,
    );

TrackEstimate _trackAt(DateTime ts) => TrackEstimate(
      timestamp: ts,
      x: 50,
      y: 0,
      sizeClass: 'M',
      typeGuess: 'test',
      typeConfidence: 0.3,
      linksUsed: 2,
      relation: 'UNKNOWN',
    );

void main() {
  group('mlDroneTypeCorroboration (contract §4)', () {
    test('qualifying guess: boost 0.10, gateWeight (conf-0.60)/0.40', () {
      final c = mlDroneTypeCorroboration(
          _ev(droneType: 'FIXED_WING', droneTypeConfidence: 0.80));
      expect(c, isNotNull);
      expect(c!.sensorId, 'ml_drone_type');
      expect(c.boost, 0.10);
      expect(c.gateWeight, closeTo(0.5, 1e-12));
      expect(c.note, 'ML type guess: FIXED_WING 80%');
    });

    test('confidence floor: 0.60 counts for nothing, 1.00 in full', () {
      final atFloor = mlDroneTypeCorroboration(
          _ev(droneType: 'SMALL_ROTOR', droneTypeConfidence: 0.60));
      expect(atFloor, isNotNull);
      expect(atFloor!.gateWeight, 0.0);
      final atTop = mlDroneTypeCorroboration(
          _ev(droneType: 'SMALL_ROTOR', droneTypeConfidence: 1.0));
      expect(atTop, isNotNull);
      expect(atTop!.gateWeight, 1.0);
    });

    test('below the floor, UNKNOWN, or missing fields: no contribution',
        () {
      expect(
          mlDroneTypeCorroboration(
              _ev(droneType: 'FIXED_WING', droneTypeConfidence: 0.59)),
          isNull);
      expect(
          mlDroneTypeCorroboration(
              _ev(droneType: 'UNKNOWN', droneTypeConfidence: 0.95)),
          isNull);
      expect(mlDroneTypeCorroboration(_ev()), isNull);
      expect(
          mlDroneTypeCorroboration(
              _ev(droneType: 'FIXED_WING', droneTypeConfidence: null)),
          isNull);
    });

    test('likely-noise: contribution gateWeight is exactly 0', () {
      final c = mlDroneTypeCorroboration(_ev(
        droneType: 'ONE_WAY_ATTACK',
        droneTypeConfidence: 0.90,
        noiseScore: 0.80,
      ));
      expect(c, isNotNull);
      expect(c!.boost, 0.10);
      expect(c.gateWeight, 0.0);
      // Just below the flag threshold the weight survives.
      final unflagged = mlDroneTypeCorroboration(_ev(
        droneType: 'ONE_WAY_ATTACK',
        droneTypeConfidence: 0.90,
        noiseScore: 0.49,
      ));
      expect(unflagged, isNotNull);
      expect(unflagged!.gateWeight, closeTo(0.75, 1e-12));
    });
  });

  group('merger integration (contract §3b/§4)', () {
    test('type-guess upgrade is at most +0.10 and confidence-gated', () {
      const base = 0.5;
      final full = mergeTrackConfidence(
        baseConfidence: base,
        contributions: [
          mlDroneTypeCorroboration(
              _ev(droneType: 'FIXED_WING', droneTypeConfidence: 1.0))!,
        ],
        trackConsistent: true,
      );
      expect(full.displayed, greaterThanOrEqualTo(base));
      expect(full.upgrade, lessThanOrEqualTo(0.10));
      expect(full.upgrade, greaterThan(0.0));

      final half = mergeTrackConfidence(
        baseConfidence: base,
        contributions: [
          mlDroneTypeCorroboration(
              _ev(droneType: 'FIXED_WING', droneTypeConfidence: 0.80))!,
        ],
        trackConsistent: true,
      );
      expect(half.upgrade, lessThan(full.upgrade));
      expect(half.upgrade, greaterThan(0.0));

      final floor = mergeTrackConfidence(
        baseConfidence: base,
        contributions: [
          mlDroneTypeCorroboration(
              _ev(droneType: 'FIXED_WING', droneTypeConfidence: 0.60))!,
        ],
        trackConsistent: true,
      );
      expect(floor.upgrade, 0.0);
      expect(floor.displayed, base);
    });

    test('noise flag withholds the upgrade, never subtracts', () {
      const base = 0.5;
      final flagged = mergeTrackConfidence(
        baseConfidence: base,
        contributions: [
          mlDroneTypeCorroboration(_ev(
            droneType: 'FIXED_WING',
            droneTypeConfidence: 0.95,
            noiseScore: 0.80,
          ))!,
        ],
        trackConsistent: true,
      );
      expect(flagged.upgrade, 0.0);
      expect(flagged.displayed, base);
      expect(flagged.displayed, greaterThanOrEqualTo(flagged.base));
    });

    test('merger never subtractive, even with an inconsistent track', () {
      final m = mergeTrackConfidence(
        baseConfidence: 0.5,
        contributions: [
          mlDroneTypeCorroboration(
              _ev(droneType: 'FIXED_WING', droneTypeConfidence: 1.0))!,
        ],
        trackConsistent: false,
      );
      expect(m.upgrade, 0.0);
      expect(m.displayed, m.base);
    });
  });

  group('flagged event is never dropped from the list (contract §3b)',
      () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    testWidgets('likely-noise event renders with tripwire data intact',
        (tester) async {
      tester.view.physicalSize = const Size(600, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);
      state.events.add(_ev(
        droneType: 'FIXED_WING',
        droneTypeConfidence: 0.72,
        noiseScore: 0.80,
      ));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: EventsListScreen(state: state),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      // Tripwire data intact: link, size/dip/duration line.
      expect(find.textContaining('nodeA'), findsOneWidget);
      expect(find.textContaining('SIZE M EST'), findsOneWidget);
      // ML type guess shown with confidence + EST + synthetic mark.
      expect(
          find.textContaining(
              'Fixed-wing class (ScanEagle/Shadow/V-BAT-like) — 72% EST (synthetic-trained)'),
          findsOneWidget);
      // Noise flag shown; the event is still listed, not dropped.
      expect(find.text('LIKELY NOISE — CHECK BEFORE ACTING'),
          findsOneWidget);
      expect(find.text('ACK 0 · FA 0 · NEW 1'), findsOneWidget);
    });
  });

  group('track-scoped ML corroboration via the merger seam', () {
    // The seam runs _mergeTrackConfidence with no sensors attached,
    // so the only upgrade source is the ML type guess. Events are
    // added newest-first, matching the live insertAll(0, ...) order.
    // Base is rfCoreConfidence(linksUsed: 2) ≈ 0.42; a qualifying
    // 0.80 guess (gateWeight 0.50, boost 0.10) upgrades by ~0.047.
    final now = DateTime.utc(2026, 12, 9, 12, 0, 0);

    AppState stateWithEvents(List<CrossingEvent> evts) {
      final state = AppState();
      addTearDown(state.dispose);
      state.events.addAll(evts);
      return state;
    }

    test('fresh guess upgrades the track', () {
      final state = stateWithEvents([
        _ev(timestamp: now,
            droneType: 'FIXED_WING', droneTypeConfidence: 0.80),
      ]);
      final merged = state.mergeTrackConfidenceForTest(now, _trackAt(now));
      expect(merged.upgrade, greaterThan(0.0));
      expect(merged.applied.map((c) => c.sensorId),
          contains('ml_drone_type'));
      expect(merged.displayed, greaterThan(merged.base));
    });

    test('61 s-old guess does not upgrade (stale vs now)', () {
      final state = stateWithEvents([
        _ev(timestamp: now.subtract(const Duration(seconds: 61)),
            droneType: 'FIXED_WING', droneTypeConfidence: 0.80),
      ]);
      final merged = state.mergeTrackConfidenceForTest(now, _trackAt(now));
      expect(merged.upgrade, 0.0);
      expect(merged.applied, isEmpty);
      expect(merged.displayed, merged.base);
    });

    test('fresh UNKNOWN does not block an older qualifying guess', () {
      final state = stateWithEvents([
        _ev(timestamp: now,
            droneType: 'UNKNOWN', droneTypeConfidence: 0.95),
        _ev(timestamp: now.subtract(const Duration(seconds: 30)),
            droneType: 'FIXED_WING', droneTypeConfidence: 0.80),
      ]);
      final merged = state.mergeTrackConfidenceForTest(now, _trackAt(now));
      expect(merged.upgrade, greaterThan(0.0));
      expect(merged.applied.map((c) => c.sensorId),
          contains('ml_drone_type'));
    });

    test('fresh sub-floor guess does not block an older qualifying guess',
        () {
      final state = stateWithEvents([
        _ev(timestamp: now,
            droneType: 'FIXED_WING', droneTypeConfidence: 0.59),
        _ev(timestamp: now.subtract(const Duration(seconds: 30)),
            droneType: 'FIXED_WING', droneTypeConfidence: 0.80),
      ]);
      final merged = state.mergeTrackConfidenceForTest(now, _trackAt(now));
      expect(merged.upgrade, greaterThan(0.0));
      expect(merged.applied.map((c) => c.sensorId),
          contains('ml_drone_type'));
    });

    test('flagged freshest withholds even when an older guess qualifies',
        () {
      // Chosen behavior (documented on _freshMlTypeCorroboration):
      // the freshest VERDICT is the track's type evidence, and a
      // likely-noise flag on it withholds the upgrade — an older
      // guess must not override the freshest verdict.
      final state = stateWithEvents([
        _ev(timestamp: now,
            droneType: 'ONE_WAY_ATTACK',
            droneTypeConfidence: 0.90,
            noiseScore: 0.80),
        _ev(timestamp: now.subtract(const Duration(seconds: 30)),
            droneType: 'FIXED_WING', droneTypeConfidence: 0.80),
      ]);
      final merged = state.mergeTrackConfidenceForTest(now, _trackAt(now));
      expect(merged.upgrade, 0.0);
      expect(merged.applied, isEmpty);
      expect(merged.displayed, merged.base);
    });

    test('guess newer than the track fix does not apply', () {
      // The event closed 30 s AFTER this fix, so it cannot have fed
      // it — even though it is fresh vs the merge time.
      final fixTime = now.subtract(const Duration(seconds: 30));
      final state = stateWithEvents([
        _ev(timestamp: now,
            droneType: 'FIXED_WING', droneTypeConfidence: 0.80),
      ]);
      final merged =
          state.mergeTrackConfidenceForTest(now, _trackAt(fixTime));
      expect(merged.upgrade, 0.0);
      expect(merged.applied, isEmpty);
    });

    test('guess 61 s before the fix does not apply', () {
      // The event closed before this track's 60 s window, so it
      // belongs to an earlier fix, not this one.
      final state = stateWithEvents([
        _ev(timestamp: now.subtract(const Duration(seconds: 61)),
            droneType: 'FIXED_WING', droneTypeConfidence: 0.80),
      ]);
      final merged = state.mergeTrackConfidenceForTest(now, _trackAt(now));
      expect(merged.upgrade, 0.0);
      expect(merged.applied, isEmpty);
    });
  });
}
