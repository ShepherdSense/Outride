/// PiCam LAN auto-discovery (Dec 15 2026): mDNS parse,
/// subnet scope, RTSP/MJPEG verification, grace, auto-tile.
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/screens/camera_feed_screen.dart';
import 'package:outride/services/picam_network_discovery.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _mdnsPacket() {
  // Response: SRV picam._rtsp._tcp.local -> picam.local:8554,
  // A picam.local -> 192.168.1.50. No compression (parser
  // must also handle it, exercised via query build below).
  List<int> name(String n) => [
        for (final l in n.split('.')) ...[l.length, ...l.codeUnits],
        0,
      ];
  final srvRdata = [
    0,
    0,
    0,
    0,
    0x21,
    0x6A,
    ...name('picam.local')
  ]; // 8554
  final out = <int>[
    0, 0, 0x84, 0, 0, 0, 0, 2, 0, 0, 0, 0, // qd0 an2
    ...name('picam._rtsp._tcp.local'),
    0, 33, 0, 1, 0, 0, 0, 120, 0, srvRdata.length, ...srvRdata,
    ...name('picam.local'),
    0, 1, 0, 1, 0, 0, 0, 120, 0, 4, 192, 168, 1, 50,
  ];
  return Uint8List.fromList(out);
}

void main() {
  test('subnet probe: private /24 only, excludes self/public/loopback', () {
    final h = subnetProbeHosts('192.168.1.10');
    expect(h.length, 253);
    expect(h, contains('192.168.1.50'));
    expect(h, isNot(contains('192.168.1.10')));
    expect(subnetProbeHosts('169.254.210.5').length, 253);
    expect(subnetProbeHosts('8.8.8.8'), isEmpty);
    expect(subnetProbeHosts('127.0.0.1'), isEmpty);
    expect(subnetProbeHosts('garbage'), isEmpty);
  });

  test('RTSP verify requires 200 + SDP video', () {
    expect(
        isRtspVideoResponse(
            'RTSP/1.0 200 OK\r\nContent-Type: application/sdp\r\n\r\nm=video 0 RTP/AVP 96'),
        isTrue);
    expect(isRtspVideoResponse('RTSP/1.0 404 Not Found\r\n\r\n'), isFalse);
    expect(isRtspVideoResponse('HTTP/1.1 200 OK\r\n\r\n'), isFalse);
    expect(
        isRtspVideoResponse(
            'RTSP/1.0 200 OK\r\nContent-Type: application/sdp\r\n\r\nm=audio 0 RTP/AVP 0'),
        isFalse,
        reason: 'audio-only SDP must not tile');
  });

  test('MJPEG verify requires 200 + multipart/jpeg', () {
    expect(
        isMjpegResponse(
            'HTTP/1.0 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=FRAME\r\n\r\n'),
        isTrue);
    expect(
        isMjpegResponse('HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n'),
        isFalse);
    expect(isMjpegResponse('HTTP/1.1 401 Unauthorized\r\n\r\n'), isFalse);
  });

  test('mDNS SRV+A parse; malformed yields empty', () {
    final c = parseMdnsResponse(_mdnsPacket());
    expect(c.length, 1);
    expect(c.single.host, '192.168.1.50');
    expect(c.single.port, 8554);
    expect(c.single.name, 'picam');
    expect(parseMdnsResponse(Uint8List.fromList([1, 2, 3])), isEmpty);
    expect(buildMdnsQuery('_rtsp._tcp.local').length, greaterThan(12));
  });

  test('measured fps parse: junk/zero -> null (never invented)', () {
    expect(parseMpvFps('29.97'), closeTo(29.97, 0.01));
    expect(parseMpvFps('0'), isNull);
    expect(parseMpvFps(''), isNull);
    expect(parseMpvFps(null), isNull);
  });

  test('discovery: verified tiles only, grace on one miss', () async {
    var present = true;
    final d = PiCamNetworkDiscovery(
      mdns: () async => const [],
      subnets: () async => ['192.168.1.50', '192.168.1.51'],
      probe: (ip, {name}) async => present && ip.endsWith('.50')
          ? PiCamDevice(
              ip: ip, kind: PiCamKind.rtsp, url: 'rtsp://$ip:8554/cam')
          : null,
    );
    await d.pollOnce();
    expect(d.devices.length, 1);
    expect(d.devices.single.url, 'rtsp://192.168.1.50:8554/cam');
    present = false;
    await d.pollOnce();
    expect(d.devices.length, 1, reason: 'one miss keeps tile');
    await d.pollOnce();
    expect(d.devices, isEmpty, reason: 'two misses remove tile');
    expect(d.statusLine, contains('No PiCam found'));
  });

  testWidgets('discovered MJPEG PiCam lists, ACTIVATE deploys tile',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: CameraFeedScreen(
          feedsOverride: [],
          picamOverride: [
            PiCamDevice(
              ip: '192.168.1.50',
              kind: PiCamKind.mjpeg,
              url: 'http://192.168.1.50:8080/stream',
              name: 'picam',
            ),
          ],
        ),
      ),
    ));
    await tester.pump();
    await tester.pump();
    // List-first (Dec 15): discovered camera appears in the list
    // deactivated, no picking; ACTIVATE deploys its tile.
    expect(find.textContaining('picam · 192.168.1.50 · MJPEG'), findsOneWidget);
    expect(find.textContaining('DEACTIVATED'), findsOneWidget);
    expect(find.textContaining('AUTO-DISCOVERED'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('activate-picam:192.168.1.50')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('AUTO-DISCOVERED'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4)); // retry timer out
  });
}
