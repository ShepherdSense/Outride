import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/camera_driver.dart';
import 'package:outride/services/oak_bridge_feed.dart';

void main() {
  test('OAK bridge port does not collide with motion webhook default', () {
    // Regression 2026-12-15: both defaulted to 49162, Outride's webhook
    // bound first, bridge could never serve /status (probe hit webhook 404).
    expect(oakBridgeStatusPort, isNot(CameraSettings().webhookPort));
    expect(oakBridgeStatusPort, 49164);
  });
}
