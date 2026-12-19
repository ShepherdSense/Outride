import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/ados_feed.dart';

void main() {
  final now = DateTime.utc(2026, 12, 11, 12);

  AdosFeed feed(Map<String, Object?> routes,
      {List<String>? seenPaths}) {
    return AdosFeed(
      host: '192.168.4.1',
      apiKey: 'test-key',
      get: (uri, headers) async {
        seenPaths?.add(uri.path);
        expect(headers['X-ADOS-Key'], 'test-key');
        final body = routes[uri.path];
        if (body == null) return (status: 404, body: '{}');
        return (status: 200, body: jsonEncode(body));
      },
    );
  }

  Map<String, Object?> baseRoutes() => {
        '/api/telemetry': {
          'position': {'lat': 35.1, 'lon': -79.0},
          'position_age_ms': 100,
        },
        '/api/vision/detections/latest': {
          'v': 4,
          'available': true,
          'stale': false,
          'camera_id': 'cam0',
          'frame_id': 7,
          'detections': [
            {
              'class_label': 'drone',
              'confidence': 0.9,
              'track_id': 3,
              'track_state': 'confirmed',
              'world_pos': [35.1005, -79.0005, 80.0],
            },
            {
              'class_label': 'person',
              'confidence': 0.95,
              'world_pos': [35.1001, -79.0001, 0.0],
            },
            {
              'class_label': 'vehicle',
              'confidence': 0.8,
              'bbox': [0.1, 0.1, 0.2, 0.2],
            },
          ],
        },
        '/api/swarm/neighbors': {
          'neighbors': [
            {'gps_ok': true, 'age_ms': 500},
            {'gps_ok': false, 'age_ms': 500},
          ],
        },
      };

  test('GET-only three read routes; positioned detection kept, '
      'person refused, bbox-only unpositioned', () async {
    final seen = <String>[];
    final f = feed(baseRoutes(), seenPaths: seen);
    await f.pollOnce(now: now);
    expect(seen, [
      '/api/telemetry',
      '/api/vision/detections/latest',
      '/api/swarm/neighbors',
    ]);
    expect(f.ownshipFix, isTrue);
    expect(f.detections.length, 1);
    expect(f.detections.first.label, 'drone');
    expect(f.unpositionedDetections, 1);
    expect(f.swarmNeighbors, 1);
    final hit = f.bestCoincidence(
        lat: 35.1005, lon: -79.0005, now: now, radiusM: 500);
    expect(hit, isNotNull);
  });

  test('world_pos far from ownship refused (ENU ambiguity)',
      () async {
    final routes = baseRoutes();
    (routes['/api/vision/detections/latest']
        as Map)['detections'] = [
      {
        'class_label': 'drone',
        'confidence': 0.9,
        'world_pos': [10.0, 10.0, 0.0],
      },
    ];
    final f = feed(routes);
    await f.pollOnce(now: now);
    expect(f.detections, isEmpty);
  });

  test('stale batch counted, not emitted',
      () async {
    final routes = baseRoutes();
    (routes['/api/vision/detections/latest'] as Map)['stale'] =
        true;
    final f = feed(routes);
    await f.pollOnce(now: now);
    expect(f.detections, isEmpty);
    expect(f.staleBatches, 1);
  });

  test('wrong wire version counted, not emitted', () async {
    final routes = baseRoutes();
    (routes['/api/vision/detections/latest'] as Map)['v'] = 3;
    final f = feed(routes);
    await f.pollOnce(now: now);
    expect(f.detections, isEmpty);
    expect(f.malformed, 1);
  });

  test('401 surfaces key-rejected status, never throws', () async {
    final f = AdosFeed(
      host: '192.168.4.1',
      apiKey: 'bad',
      get: (uri, headers) async => (status: 401, body: '{}'),
    );
    await f.pollOnce(now: now);
    expect(f.lastError, contains('pairing key rejected'));
  });

  test('endpoint label never invents a host', () {
    expect(AdosFeed(host: '').endpointLabel, 'no address set');
    expect(AdosFeed(host: '192.168.4.1').endpointLabel,
        'http://192.168.4.1:8080');
  });
}
