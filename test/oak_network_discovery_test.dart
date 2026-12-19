import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/oak_network_discovery.dart';
import 'package:outride/services/uvc_camera_feed.dart';

void main() {
  test('parses oakctl json, skips usb-only', () {
    final d = parseOakctlDeviceList(
        '{"items":[{"serial_number":"2292378820","model":"Luxonis, Inc. OAK4-D R9","ip_addresses":["169.254.210.13"],"os":"Luxonis OS RVC4 1.20.5","agent_version":"0.17.0"},{"serial_number":"x","model":"usb","ip_addresses":[]}]}');
    expect(d.length, 1);
    expect(d.single.ip, '169.254.210.13');
  });
  test('subnet probe status identifies OAK, rejects other', () {
    expect(parseOakStreamStatus('192.168.137.29','{"fps":30.6,"detections":0}')?.ip,'192.168.137.29');
    expect(parseOakStreamStatus('192.168.1.5','{"hello":1}'), isNull);
    expect(subnetHosts('192.168.137.1').length, 254);
    expect(subnetHosts('bad'), isEmpty);
  });
  test('downscale caps width and keeps rgba', () {
    final f = downscaleRgbaFrame(Uint8List(1920 * 1080 * 4), 1920, 1080);
    expect(f.width, lessThanOrEqualTo(640));
    expect(f.rgbaBytes!.length, f.width * f.height * 4);
    expect(f.rgbBytes.length, f.width * f.height * 3);
  });
}
