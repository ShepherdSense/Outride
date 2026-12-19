import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/aryaos_cot.dart';
import 'package:outride/services/cot_listener.dart';

String _sparrow({
  String uid = 'sparrow-droneid-station1-drone-ABC123',
  String callsign = 'UAS-ABC123',
  String type = 'a-u-A-M-F-Q-r',
  String protocol = 'astm_nan',
  String serial = 'ABC123',
  double lat = 35.1,
  double lon = -79.0,
  DateTime? time,
}) {
  final ts = (time ?? DateTime.now().toUtc()).toIso8601String();
  return '<event version="2.0" uid="$uid" type="$type" time="$ts" '
      'start="$ts" stale="$ts" how="m-g">'
      '<point lat="$lat" lon="$lon" hae="80.0" ce="25.0" le="25.0"/>'
      '<detail><contact callsign="$callsign"/>'
      '<track course="270.0" speed="9.0"/>'
      '<__droneid serial="$serial" protocol="$protocol" '
      'rssi="-71"/></detail></event>';
}

CotListener _listener({bool sparrow = true, bool aryaos = false}) =>
    CotListener(
        config: CotListenerConfig(
            enabled: true,
            cooperativeEnabled: aryaos,
            sparrowEnabled: sparrow));

void main() {
  test('sparrow drone point kept, corroborates +0.10 class', () {
    final l = _listener();
    final now = DateTime.now().toUtc();
    l.handleDatagram(utf8.encode(_sparrow(time: now)), now);
    expect(l.cooperativeCountFor(CooperativeFeed.sparrow), 1);
    final hits = l.checkCooperativeCoincidence(
        [const TrackPosition(id: 't', lat: 35.1, lon: -79.0)], now);
    expect(hits.length, 1);
    expect(hits.first.boost, 0.10);
    expect(hits.first.track.identityClaim, 'ABC123');
  });

  test('disabled sparrow keeps nothing', () {
    final l = _listener(sparrow: false);
    final now = DateTime.now().toUtc();
    l.handleDatagram(utf8.encode(_sparrow(time: now)), now);
    expect(l.cooperativeCount, 0);
  });

  test('operator point listed, never votes', () {
    final l = _listener();
    final now = DateTime.now().toUtc();
    l.handleDatagram(
        utf8.encode(_sparrow(
            uid: 'sparrow-droneid-station1-drone-ABC123-op',
            callsign: 'OP-ABC123',
            type: 'a-u-G',
            time: now)),
        now);
    expect(l.cooperativeCountFor(CooperativeFeed.sparrow), 1);
    expect(
        l.checkCooperativeCoincidence(
            [const TrackPosition(id: 't', lat: 35.1, lon: -79.0)],
            now),
        isEmpty);
  });

  test('SSID-only refused (receiver position, not drone)', () {
    final l = _listener();
    final now = DateTime.now().toUtc();
    l.handleDatagram(
        utf8.encode(_sparrow(protocol: 'wifi_ssid', time: now)), now);
    expect(l.cooperativeCount, 0);
  });

  test('delete event removes track', () {
    final l = _listener();
    final now = DateTime.now().toUtc();
    l.handleDatagram(utf8.encode(_sparrow(time: now)), now);
    expect(l.cooperativeCount, 1);
    final ts = now.toIso8601String();
    final del = '<event version="2.0" '
        'uid="sparrow-droneid-station1-drone-ABC123-del" '
        'type="t-x-d-d" time="$ts" start="$ts" stale="$ts">'
        '<point lat="0" lon="0" hae="0" ce="0" le="0"/>'
        '<detail><link uid="sparrow-droneid-station1-drone-ABC123" '
        'type="a-u-A-M-F-Q-r" relation="p-p"/>'
        '<__forcedelete/></detail></event>';
    l.handleDatagram(utf8.encode(del), now);
    expect(l.cooperativeCount, 0);
  });

  test('home point by uid suffix never votes', () {
    final l = _listener();
    final now = DateTime.now().toUtc();
    l.handleDatagram(
        utf8.encode(_sparrow(
            uid: 'sparrow-droneid-station1-drone-ABC123-home',
            callsign: 'TAKEOFF1',
            time: now)),
        now);
    expect(
        l.checkCooperativeCoincidence(
            [const TrackPosition(id: 't', lat: 35.1, lon: -79.0)],
            now),
        isEmpty);
  });

  test('same serial via AryaOS and Sparrow is one track', () {
    final l = _listener(aryaos: true);
    final now = DateTime.now().toUtc();
    l.handleDatagram(utf8.encode(_sparrow(time: now)), now);
    final ts = now.toIso8601String();
    final arya = '<event version="2.0" uid="RID-ABC123" '
        'type="a-u-A-M-F-Q-r" time="$ts" start="$ts" stale="$ts">'
        '<point lat="35.1" lon="-79.0" hae="80" ce="25" le="25"/>'
        '<detail><contact callsign="RID-ABC123"/>'
        '<remarks>Remote ID ABC123</remarks></detail></event>';
    l.handleDatagram(utf8.encode(arya), now);
    expect(l.cooperativeCount, 1);
  });
}

void sparrowHomeRegression() {}
