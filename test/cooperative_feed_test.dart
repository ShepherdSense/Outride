import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/cooperative_feed.dart';
import 'package:outride/state/app_state.dart';

String dg(Map<String, Object?> m) => jsonEncode({
      'type': 'cooperative_track',
      'feed': 'airspace',
      'identity': 'ABC123',
      'lat': 35.1,
      'lon': -79.0,
      ...m,
    });

void main() {
  final now = DateTime.utc(2026, 12, 11, 12);

  group('CooperativeFeedStore', () {
    test('accepts enabled feed, refuses disabled/foreign', () {
      final s = CooperativeFeedStore();
      expect(
          s.ingest(dg({}), enabledFeeds: {CoopFeed.airspace}, now: now),
          isNotNull);
      expect(s.ingest(dg({}), enabledFeeds: const {}, now: now), isNull);
      expect(
          s.ingest(dg({'feed': 'remoteid-sentinel'}),
              enabledFeeds: {CoopFeed.airspace}, now: now),
          isNull);
      expect(
          s.ingest('{"type":"sensor_obs"}',
              enabledFeeds: {CoopFeed.airspace}, now: now),
          isNull);
    });

    test('zero position and bad coords refused', () {
      final s = CooperativeFeedStore();
      expect(
          s.ingest(dg({'lat': 0, 'lon': 0}),
              enabledFeeds: {CoopFeed.airspace}, now: now),
          isNull);
      expect(
          s.ingest(dg({'lat': 999}),
              enabledFeeds: {CoopFeed.airspace}, now: now),
          isNull);
    });

    test('same identity across feeds is one track', () {
      final s = CooperativeFeedStore();
      s.ingest(dg({'t': now.millisecondsSinceEpoch / 1000}),
          enabledFeeds: {CoopFeed.airspace, CoopFeed.remoteIdSentinel},
          now: now);
      s.ingest(
          dg({
            'feed': 'remoteid-sentinel',
            't': now.millisecondsSinceEpoch / 1000 + 1,
          }),
          enabledFeeds: {CoopFeed.airspace, CoopFeed.remoteIdSentinel},
          now: now.add(const Duration(seconds: 1)));
      expect(s.fresh(now.add(const Duration(seconds: 1))).length, 1);
    });

    test('RID SOURCE placeholder is no identity', () {
      expect(normalizeIdentity('RID SOURCE'), isNull);
      expect(normalizeIdentity(' abc '), 'ABC');
    });

    test('coincidence: boost class, exclusion, trust gate', () {
      final s = CooperativeFeedStore();
      s.ingest(dg({'t': now.millisecondsSinceEpoch / 1000}),
          enabledFeeds: {CoopFeed.airspace}, now: now);
      final hit = s.bestCoincidence(
          lat: 35.1, lon: -79.0, now: now, radiusM: 500);
      expect(hit, isNotNull);
      expect(CooperativeFeedStore.boost, 0.10);
      expect(
          s.bestCoincidence(
              lat: 35.1,
              lon: -79.0,
              now: now,
              radiusM: 500,
              excludeIdentities: {'ABC123'}),
          isNull);
      final s2 = CooperativeFeedStore();
      s2.ingest(
          dg({
            'feed': 'remoteid-sentinel',
            'trust': 'spoofed',
            't': now.millisecondsSinceEpoch / 1000,
          }),
          enabledFeeds: {CoopFeed.remoteIdSentinel},
          now: now);
      expect(
          s2.bestCoincidence(
              lat: 35.1, lon: -79.0, now: now, radiusM: 500),
          isNull);
    });

    test('grader flags implausible jump, advisory only', () {
      final s = CooperativeFeedStore();
      s.ingest(
          dg({'t': now.millisecondsSinceEpoch / 1000}),
          enabledFeeds: {CoopFeed.airspace},
          now: now);
      s.ingest(
          dg({
            'lat': 36.1,
            't': now.millisecondsSinceEpoch / 1000 + 2,
          }),
          enabledFeeds: {CoopFeed.airspace},
          now: now.add(const Duration(seconds: 2)));
      expect(s.grader.isFlagged('ABC123', now.add(const Duration(seconds: 2))), isTrue);
      expect(
          s.bestCoincidence(
              lat: 36.1,
              lon: -79.0,
              now: now.add(const Duration(seconds: 2)),
              radiusM: 500),
          isNull);
    });

    test('disabled feed stops voting immediately (review B1)', () {
      final s = CooperativeFeedStore();
      s.ingest(dg({'t': now.millisecondsSinceEpoch / 1000}),
          enabledFeeds: {CoopFeed.airspace}, now: now);
      expect(
          s.bestCoincidence(
              lat: 35.1,
              lon: -79.0,
              now: now,
              radiusM: 500,
              enabledFeeds: {CoopFeed.remoteIdSentinel}),
          isNull);
      s.retainFeeds({CoopFeed.remoteIdSentinel});
      expect(s.fresh(now), isEmpty);
    });

    test('spoofed verdict sticky across feeds', () {
      final s = CooperativeFeedStore();
      s.ingest(
          dg({
            'feed': 'remoteid-sentinel',
            'trust': 'spoofed',
            't': now.millisecondsSinceEpoch / 1000,
          }),
          enabledFeeds: {CoopFeed.airspace, CoopFeed.remoteIdSentinel},
          now: now);
      s.ingest(
          dg({'t': now.millisecondsSinceEpoch / 1000 + 1}),
          enabledFeeds: {CoopFeed.airspace, CoopFeed.remoteIdSentinel},
          now: now.add(const Duration(seconds: 1)));
      expect(
          s.bestCoincidence(
              lat: 35.1,
              lon: -79.0,
              now: now.add(const Duration(seconds: 1)),
              radiusM: 500),
          isNull);
      expect(s.blockedIdentities(now), contains('ABC123'));
    });
  });

  test('settings round-trip, defaults off, no key in JSON', () {
    final d = AppSettings();
    expect(d.sparrowEnabled, isFalse);
    expect(d.airspaceEnabled, isFalse);
    expect(d.remoteIdSentinelEnabled, isFalse);
    expect(d.adosEnabled, isFalse);
    final restored = AppSettings()
      ..applyJson(AppSettings(
        sparrowEnabled: true,
        airspaceEnabled: true,
        remoteIdSentinelEnabled: true,
        adosEnabled: true,
        adosHost: '192.168.4.1',
      ).toJson());
    expect(restored.sparrowEnabled, isTrue);
    expect(restored.airspaceEnabled, isTrue);
    expect(restored.remoteIdSentinelEnabled, isTrue);
    expect(restored.adosEnabled, isTrue);
    expect(restored.adosHost, '192.168.4.1');
    expect(jsonEncode(restored.toJson()).contains('ados_api_key'),
        isFalse);
  });
}
