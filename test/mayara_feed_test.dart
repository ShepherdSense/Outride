import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/mayara_feed.dart';
import 'package:outride/state/app_state.dart';

void main() {
  final now = DateTime.utc(2026, 12, 12, 12);

  // Fixtures verbatim in shape from the Signal K Radar API
  // v3.4.0 documentation (mayara-server is the reference
  // provider): radars envelope + ARPA target list.
  Map<String, Object?> radarsBody() => {
        'version': '3.4.0',
        'radars': {
          'nav1034A': {
            'brand': 'Navico',
            'model': 'HALO',
            'name': 'HALO 034A',
            'radarIpAddress': '192.168.1.50',
          },
        },
      };

  List<Object?> targetsBody() => [
        {
          'id': 1,
          'status': 'tracking',
          'position': {
            'bearing': 0.789,
            'distance': 1852,
            'latitude': 52.3702,
            'longitude': 4.8952,
          },
          'motion': {'course': 3.14159, 'speed': 3.34},
          'danger': {'cpa': 150, 'tcpa': 324},
          'acquisition': 'auto',
          'sourceZone': 1,
          'firstSeen': '2026-12-12T11:55:00Z',
          'lastSeen': '2026-12-12T12:00:00Z',
        },
        {
          // Bearing/distance only: radar position unavailable.
          'id': 2,
          'status': 'tracking',
          'position': {'bearing': 1.57, 'distance': 900},
          'acquisition': 'manual',
          'lastSeen': '2026-12-12T12:00:00Z',
        },
        {
          'id': 3,
          'status': 'acquiring',
          'position': {
            'bearing': 0.1,
            'distance': 400,
            'latitude': 52.3705,
            'longitude': 4.8955,
          },
          'lastSeen': '2026-12-12T12:00:00Z',
        },
      ];

  MayaraFeed feed({
    List<String>? seenPaths,
    int targetsStatus = 200,
    Object? targets,
    Object? radars,
  }) {
    return MayaraFeed(
      host: '192.168.1.20',
      get: (uri) async {
        seenPaths?.add(uri.path);
        if (uri.path == MayaraFeed.radarsPath) {
          return (status: 200, body: jsonEncode(radars ?? radarsBody()));
        }
        if (uri.path.endsWith('/targets')) {
          return (
            status: targetsStatus,
            body: jsonEncode(targets ?? targetsBody())
          );
        }
        return (status: 404, body: '{}');
      },
    );
  }

  group('protocol parsing (Signal K Radar API v3.4.0 fixtures)', () {
    test('radars envelope + targets parse with unit conversion', () async {
      final paths = <String>[];
      final f = feed(seenPaths: paths);
      await f.pollOnce(now: now);
      expect(f.lastError, isNull);
      expect(f.apiVersion, '3.4.0');
      expect(f.radars.keys, ['nav1034A']);
      expect(f.radars['nav1034A'], contains('Navico'));
      // GET-only discipline: exactly the two read routes.
      expect(paths, [
        '/signalk/v2/api/vessels/self/radars',
        '/signalk/v2/api/vessels/self/radars/nav1034A/targets',
      ]);
      expect(f.tracks, hasLength(3));
      final t = f.tracks.firstWhere((t) => t.targetId == 1);
      expect(t.status, MayaraTargetStatus.tracking);
      expect(t.lat, 52.3702);
      expect(t.lon, 4.8952);
      expect(t.bearingDeg, closeTo(45.2, 0.1)); // 0.789 rad
      expect(t.distanceM, 1852);
      expect(t.courseDeg, closeTo(180, 0.1)); // pi rad
      expect(t.speedMps, 3.34);
      expect(t.cpaM, 150);
      expect(t.tcpaS, 324);
      expect(t.acquisition, 'auto');
      expect(t.simulated, isFalse);
      expect(f.positionedCount, 2);
      expect(f.unpositionedCount, 1);
    });

    test('default port is 6502; explicit port respected', () {
      expect(MayaraFeed(host: '10.0.0.5').baseUri.port, 6502);
      expect(MayaraFeed(host: '10.0.0.5:7000').baseUri.port, 7000);
    });

    test('501 surfaces the --targets arpa hint, never throws', () async {
      final f = feed(targetsStatus: 501);
      await f.pollOnce(now: now);
      expect(f.lastError, contains('501'));
      expect(f.lastError, contains('--targets arpa'));
      expect(f.tracks, isEmpty);
    });

    test('snapshot semantics: vanished target is gone next poll', () async {
      var body = targetsBody();
      final f = MayaraFeed(
        host: 'h',
        get: (uri) async => uri.path == MayaraFeed.radarsPath
            ? (status: 200, body: jsonEncode(radarsBody()))
            : (status: 200, body: jsonEncode(body)),
      );
      await f.pollOnce(now: now);
      expect(f.tracks, hasLength(3));
      body = [targetsBody().first];
      await f.pollOnce(now: now.add(const Duration(seconds: 2)));
      expect(f.tracks, hasLength(1));
    });
  });

  group('malformed input resilience', () {
    test('garbage entries counted and skipped, good ones kept', () async {
      final f = feed(targets: [
        'not a map',
        {'status': 'tracking'}, // no id
        {'id': 'x', 'status': 'tracking'},
        {
          'id': 7,
          'status': 'tracking',
          'position': {
            'bearing': 270, // degrees in a radians field: dropped
            'distance': -5,
            'latitude': 0,
            'longitude': 0, // no-position sentinel
          },
          'motion': {'course': 99, 'speed': 5000},
          'lastSeen': 'not a time',
        },
        targetsBody().first,
      ]);
      await f.pollOnce(now: now);
      expect(f.lastError, isNull);
      expect(f.malformed, 3);
      final odd = f.tracks.firstWhere((t) => t.targetId == 7);
      expect(odd.positioned, isFalse);
      expect(odd.bearingDeg, isNull);
      expect(odd.distanceM, isNull);
      expect(odd.courseDeg, isNull);
      expect(odd.speedMps, isNull);
      expect(odd.lastSeen, isNull);
      expect(f.tracks, hasLength(2));
    });

    test('non-JSON and wrong-shape bodies land in lastError', () async {
      final f = MayaraFeed(
        host: 'h',
        get: (uri) async => (status: 200, body: '<html>nope'),
      );
      await f.pollOnce(now: now);
      expect(f.lastError, isNotNull);
      expect(f.tracks, isEmpty);

      final g = feed(radars: ['a', 'list'], targets: {'not': 'a list'});
      await g.pollOnce(now: now);
      expect(g.tracks, isEmpty);
      expect(g.malformed, greaterThan(0));
      // Wrong-shape 200 is a surfaced failure, not a quiet
      // zero-radar success.
      expect(g.lastError, contains('wrong shape'));
    });

    test('future lastSeen cannot pin freshness', () async {
      final body = targetsBody();
      (body.first as Map)['lastSeen'] = '2027-01-01T00:00:00Z';
      final f = feed(targets: body);
      await f.pollOnce(now: now);
      final t = f.tracks.firstWhere((t) => t.targetId == 1);
      expect(t.freshnessAnchor, now);
      // Two minutes later it no longer votes.
      final hit = f.bestCoincidence(
        lat: 52.3702,
        lon: 4.8952,
        now: now.add(const Duration(minutes: 2)),
        radiusM: 300,
      );
      expect(hit, isNull);
    });
  });

  group('corroboration discipline', () {
    test('boost is the +0.10 cooperative class, one best vote', () async {
      expect(MayaraFeed.boost, 0.10);
      final f = feed();
      await f.pollOnce(now: now);
      final hit =
          f.bestCoincidence(lat: 52.3702, lon: 4.8952, now: now, radiusM: 300);
      expect(hit, isNotNull);
      expect(hit!.track.targetId, 1);
      expect(hit.freshness01, closeTo(1.0, 0.01));
    });

    test('acquiring and bearing-only tracks never vote', () async {
      final f = feed();
      await f.pollOnce(now: now);
      // Exactly on the acquiring target, far from the tracking one
      // is impossible here (they are ~40 m apart), so shrink the
      // radius to isolate it.
      final hit =
          f.bestCoincidence(lat: 52.3705, lon: 4.8955, now: now, radiusM: 5);
      expect(hit, isNull);
    });

    test('stale tracking target does not vote', () async {
      final f = feed();
      await f.pollOnce(now: now);
      final hit = f.bestCoincidence(
        lat: 52.3702,
        lon: 4.8952,
        now: now.add(const Duration(seconds: 61)),
        radiusM: 300,
      );
      expect(hit, isNull);
    });
  });

  group('dark-vessel classification', () {
    MayaraArpaTrack track({double lat = 52.3702, double lon = 4.8952}) =>
        MayaraArpaTrack(
          radarId: 'nav1034A',
          targetId: 1,
          status: MayaraTargetStatus.tracking,
          receivedAt: now,
          lat: lat,
          lon: lon,
          lastSeen: now,
        );

    test('matching fresh AIS position -> matched with claim', () {
      final m = classifyMayaraTracks(
        [track()],
        [
          MayaraCooperativePosition(
              lat: 52.3703, lon: 4.8953, time: now, identityClaim: '244123456'),
        ],
        cooperativeSourceEnabled: true,
        now: now,
      );
      expect(m['nav1034A:1']!.match, MayaraIdentityMatch.matched);
      expect(m['nav1034A:1']!.identityClaim, '244123456');
    });

    test('no AIS heard with source enabled -> dark candidate', () {
      final m = classifyMayaraTracks(
        [track()],
        [
          MayaraCooperativePosition(
              lat: 53.0, lon: 5.5, time: now, identityClaim: '999'),
        ],
        cooperativeSourceEnabled: true,
        now: now,
      );
      expect(m['nav1034A:1']!.match, MayaraIdentityMatch.darkCandidate);
      final line = mayaraEvidenceLine(track(), 120,
          match: MayaraIdentityMatch.darkCandidate);
      expect(line, contains('dark candidate'));
      expect(line, contains('not an identification'));
      expect(line, contains('not confirmed'));
    });

    test('stale AIS does not match', () {
      final m = classifyMayaraTracks(
        [track()],
        [
          MayaraCooperativePosition(
              lat: 52.3702,
              lon: 4.8952,
              time: now.subtract(const Duration(minutes: 30)),
              identityClaim: '244123456'),
        ],
        cooperativeSourceEnabled: true,
        now: now,
      );
      expect(m['nav1034A:1']!.match, MayaraIdentityMatch.darkCandidate);
    });

    test('no cooperative source -> unchecked, never dark', () {
      final m = classifyMayaraTracks(
        [track()],
        const [],
        cooperativeSourceEnabled: false,
        now: now,
      );
      expect(m['nav1034A:1']!.match, MayaraIdentityMatch.unchecked);
    });

    test('unpositioned track is unchecked even with AIS on', () {
      final track2 = MayaraArpaTrack(
        radarId: 'nav1034A',
        targetId: 2,
        status: MayaraTargetStatus.tracking,
        receivedAt: now,
        bearingDeg: 90,
        distanceM: 900,
      );
      final m = classifyMayaraTracks(
        [track2],
        const [],
        cooperativeSourceEnabled: true,
        now: now,
      );
      expect(m['nav1034A:2']!.match, MayaraIdentityMatch.unchecked);
    });
  });

  group('simulated mode', () {
    test('synthetic tracks labeled SIMULATED, no network touched', () async {
      var networkTouched = false;
      final f = MayaraFeed(
        host: '',
        simulated: true,
        simOriginProvider: () => (lat: 35.1, lon: -79.0),
        get: (uri) async {
          networkTouched = true;
          return (status: 200, body: '{}');
        },
      );
      await f.pollOnce(now: now);
      expect(networkTouched, isFalse);
      expect(f.tracks, isNotEmpty);
      expect(f.tracks.every((t) => t.simulated), isTrue);
      expect(f.tracks.every((t) => t.shownName.contains('SIMULATED')), isTrue);
      expect(f.statusLine, contains('SIMULATED'));
      expect(f.endpointLabel, contains('SIMULATED'));
      // A simulated tracking vessel corroborates like a real one
      // (that is the point of the exercise lane), still +0.10.
      final vessel = f.tracks.firstWhere((t) => t.targetId == 1);
      final hit = f.bestCoincidence(
          lat: vessel.lat!, lon: vessel.lon!, now: now, radiusM: 300);
      expect(hit, isNotNull);
      expect(hit!.track.simulated, isTrue);
      final line = mayaraEvidenceLine(hit.track, hit.distanceM);
      expect(line, contains('SIMULATED'));
    });

    test('no origin -> no synthetic tracks, honest status', () async {
      final f =
          MayaraFeed(host: '', simulated: true, simOriginProvider: () => null);
      await f.pollOnce(now: now);
      expect(f.tracks, isEmpty);
      expect(f.statusLine, contains('SIMULATED'));
    });
  });

  group('settings', () {
    test('default off, host empty, JSON round-trips', () {
      final s = AppSettings();
      expect(s.mayaraEnabled, isFalse);
      expect(s.mayaraHost, '');
      final j = s.toJson();
      expect(j['mayaraEnabled'], isFalse);
      final back = AppSettings()
        ..applyJson(
            {...j, 'mayaraEnabled': true, 'mayaraHost': '10.0.0.9:6502'});
      expect(back.mayaraEnabled, isTrue);
      expect(back.mayaraHost, '10.0.0.9:6502');
      // Old settings JSON without the keys stays default-off.
      final old = AppSettings()..applyJson({...j}..remove('mayaraEnabled'));
      expect(old.mayaraEnabled, isFalse);
    });
  });
}
