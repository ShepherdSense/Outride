import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/eud_camera_controller.dart';
import 'package:outride/services/eud_flip_activation.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final t0 = DateTime(2026, 12, 15, 20);

  FlipEvent? feed(FlipUpDetector d, double y, double z, int ms) =>
      d.onSample(0, y, z, t0.add(Duration(milliseconds: ms)));

  group('FlipUpDetector', () {
    test('stowed then raised sustained fires once', () {
      final d = FlipUpDetector();
      expect(feed(d, 0, -9.8, 0), isNull);
      expect(feed(d, 0, -9.8, 600), isNull); // stowed latched
      expect(feed(d, 9.8, 0, 700), isNull); // raise candidate
      expect(feed(d, 9.8, 0, 1400), FlipEvent.flippedUp);
      expect(feed(d, 9.8, 0, 2000), isNull); // no retrigger
    });

    test('already raised at arm never fires (no surprise start)', () {
      final d = FlipUpDetector();
      expect(feed(d, 9.8, 0, 0), isNull);
      expect(feed(d, 9.8, 0, 5000), isNull);
    });

    test('brief raise / shake does not fire (debounce)', () {
      final d = FlipUpDetector();
      feed(d, 0, -9.8, 0);
      feed(d, 0, -9.8, 600);
      expect(feed(d, 9.8, 0, 700), isNull);
      expect(feed(d, 20, 20, 900), isNull); // shake resets
      expect(feed(d, 9.8, 0, 1000), isNull);
      expect(feed(d, 9.8, 0, 1400), isNull); // <600ms sustained
    });

    test('stow after flip fires stowed after longer debounce', () {
      final d = FlipUpDetector();
      feed(d, 0, -9.8, 0);
      feed(d, 0, -9.8, 600);
      feed(d, 9.8, 0, 700);
      expect(feed(d, 9.8, 0, 1400), FlipEvent.flippedUp);
      expect(feed(d, 0, -9.8, 2000), isNull);
      expect(feed(d, 0, -9.8, 3000), isNull);
      expect(feed(d, 0, -9.8, 3600), FlipEvent.stowed);
    });
  });

  group('controller flip integration', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('test/eud_flip');
    final calls = <String>[];

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'status') return {'running': true};
        return true;
      });
      // permission_handler channel: camera+notification granted.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async {
          if (call.method == 'requestPermissions') {
            return {1: 1, 17: 1}; // camera, notification = granted
          }
          return 1;
        },
      );
    });

    Future<void> flip(EudCameraController c, int base) async {
      await c.onAccelSample(0, 0, -9.8, t0.add(Duration(milliseconds: base)));
      await c.onAccelSample(
          0, 0, -9.8, t0.add(Duration(milliseconds: base + 600)));
      await c.onAccelSample(
          0, 9.8, 0, t0.add(Duration(milliseconds: base + 700)));
      await c.onAccelSample(
          0, 9.8, 0, t0.add(Duration(milliseconds: base + 1400)));
    }

    test('armed flip auto-starts; manual off latch blocks re-flip',
        () async {
      final c = EudCameraController(channel: channel, isAndroid: true, accelStream: const Stream.empty());
      expect(await c.armFlipActivation(), isTrue);
      await flip(c, 0);
      expect(c.running, isTrue);
      expect(c.autoStarted, isTrue);
      expect(calls, contains('start'));

      await c.disable(); // manual off wins
      expect(c.running, isFalse);
      calls.clear();
      // Stow long enough to reset, then flip again past cooldown.
      await c.onAccelSample(0, 0, -9.8, t0.add(const Duration(seconds: 20)));
      await flip(c, 21000);
      expect(calls, isNot(contains('start')));
      expect(c.running, isFalse);
    });

    test('mode selector persists; OFF wins and disarms', () async {
      SharedPreferences.setMockInitialValues({});
      final c = EudCameraController(
          channel: channel,
          isAndroid: true,
          accelStream: const Stream.empty());
      await c.setMode(EudCameraMode.auto);
      expect(c.mode, EudCameraMode.auto);
      expect(c.flipArmed, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('eud_camera_mode'), 'auto');
      await c.setMode(EudCameraMode.off);
      expect(c.mode, EudCameraMode.off);
      expect(c.flipArmed, isFalse);
      expect(prefs.getString('eud_camera_mode'), 'off');
      // Persisted ON restores selected but never auto-starts.
      await prefs.setString('eud_camera_mode', 'on');
      final c2 = EudCameraController(
          channel: channel,
          isAndroid: true,
          accelStream: const Stream.empty());
      calls.clear();
      await c2.restoreMode();
      expect(c2.mode, EudCameraMode.on);
      expect(calls, isNot(contains('start')));
    });

    test('unarmed flip does nothing', () async {
      final c = EudCameraController(channel: channel, isAndroid: true, accelStream: const Stream.empty());
      await flip(c, 0);
      expect(calls, isEmpty);
      expect(c.running, isFalse);
    });
  });
}
