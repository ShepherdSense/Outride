/// Sensors → Camera split-screen + Drone/Camera separation
/// (Dec 14 2026, Jeremy): Camera is its own sensor showing
/// auto-connected USB cameras split-screen; Drone is its own
/// sensor for picking drone camera feeds.
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/screens/camera_feed_screen.dart';
import 'package:outride/screens/sensors_screen.dart';
import 'package:outride/services/experimental_sensors.dart';
import 'package:outride/services/uvc_camera_feed.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

UvcCameraFeed _feed(String id, String name) => UvcCameraFeed(
      camera: UvcCameraInfo(id: id, name: name),
      discovery: const UnavailableUvcDiscovery(),
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test('fitTileRect rehomes off-canvas saved rect (OAK4-D)', () {
    const home = Rect.fromLTWH(6, 6, 580, 300);
    const vp = Size(1200, 800);
    expect(fitTileRect(const Rect.fromLTWH(6, 2400, 580, 400), home, vp), home);
    expect(fitTileRect(const Rect.fromLTWH(3000, 6, 580, 400), home, vp), home);
    final partial = fitTileRect(const Rect.fromLTWH(1100, 760, 580, 400), home, vp);
    expect(partial.top, lessThanOrEqualTo(740));
    expect(partial.left, lessThanOrEqualTo(1080));
    // Small viewport must not throw inverted clamp (review blocker).
    expect(fitTileRect(const Rect.fromLTWH(6,6,580,400), home, const Size(200,150)).width, 200);
  });
  testWidgets('no cameras: honest plug-in empty state', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: CameraFeedScreen(feedsOverride: [])),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('No USB camera connected'), findsOneWidget);
    expect(find.textContaining('appears in the list'), findsWidgets);
  });

  testWidgets('multiple cameras split the screen, one tile each',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final feeds = [
      _feed('1', 'Logi Webcam C920e'),
      _feed('2', 'OAK-D Pro'),
      _feed('3', 'USB Camera 3'),
      _feed('4', 'USB Camera 4'),
    ];
    for (final f in feeds) {
      addTearDown(f.dispose);
      f.latestFrame.value = UvcRgbFrame(
        width: 4,
        height: 2,
        rgbBytes: Uint8List.fromList(List.filled(4 * 2 * 3, 128)),
      );
    }
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CameraFeedScreen(feedsOverride: feeds)),
    ));
    await tester.pump();
    expect(find.textContaining('4 cameras listed, 0 active'), findsOneWidget);
    expect(find.byKey(const ValueKey('tile-uvc:1')), findsNothing);
    for (final id in ['uvc:1','uvc:2','uvc:3','uvc:4']) {
      await tester.tap(find.byKey(ValueKey('activate-$id')));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 400));
    for (final name in [
      'Logi Webcam C920e',
      'OAK-D Pro',
      'USB Camera 3',
      'USB Camera 4',
    ]) {
      expect(find.textContaining(name), findsWidgets);
    }
    // 2x2 split: tiles in distinct quadrants.
    final a = tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:1')));
    final b = tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:2')));
    final c = tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:3')));
    expect(b.dx, greaterThan(a.dx));
    expect(c.dy, greaterThan(a.dy));
    // Tap a tile: full-screen; tap again: back to grid.
    await tester.tap(find.textContaining('OAK-D Pro').last);
    await tester.pump();
    expect(find.byKey(const ValueKey('tile-uvc:1')), findsNothing);
    expect(find.textContaining('tap to return to grid'), findsOneWidget);
    await tester.tap(find.textContaining('OAK-D Pro').last);
    await tester.pump();
    expect(find.byKey(const ValueKey('tile-uvc:1')), findsOneWidget);
    expect(tester.takeException(), isNull);
    // Unplug first camera: remaining tiles keep their own
    // feeds (keyed tiles, review Dec 14).
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: CameraFeedScreen(feedsOverride: feeds.sublist(1))),
    ));
    await tester.pump();
    expect(find.textContaining('Logi Webcam C920e'), findsNothing);
    expect(find.textContaining('3 cameras listed'), findsOneWidget);
    expect(find.textContaining('OAK-D Pro'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tiles drag, resize, snap and reset', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final feeds = [_feed('1', 'Cam A'), _feed('2', 'Cam B')];
    for (final f in feeds) { addTearDown(f.dispose); }
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CameraFeedScreen(feedsOverride: feeds))));
    await tester.pump();
    await tester.pump();
    expect(find.text('RESET LAYOUT'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('activate-uvc:1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('activate-uvc:2')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final before = tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:1')));
    final otherBefore = tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:2')));
    await tester.drag(find.textContaining('⠿ Cam A'), const Offset(63, 47));
    await tester.pump();
    final after = tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:1')));
    expect(after.dx % 20, 0); // snapped to 20px grid
    expect(after.dy, greaterThan(before.dy));
    expect(after.dx, greaterThan(before.dx));
    // Dragging A must not move B (review blocker).
    expect(tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:2'))), otherBefore);
    final sizeBefore = tester.getSize(find.byKey(const ValueKey('tile-uvc:1')));
    await tester.drag(find.byIcon(Icons.open_in_full).first, const Offset(83, 63));
    await tester.pump();
    final sizeAfter = tester.getSize(find.byKey(const ValueKey('tile-uvc:1')));
    expect(sizeAfter.width % 20, 0);
    expect(sizeAfter.height % 20, 0);
    expect(sizeAfter.width, greaterThan(sizeBefore.width));
    await tester.tap(find.text('RESET LAYOUT'));
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(const ValueKey('tile-uvc:1'))), before);
    expect(tester.takeException(), isNull);
  });

  testWidgets('list first deactivated, activate deploys tile and persists',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final feeds = [_feed('1', 'Cam A'), _feed('2', 'Cam B')];
    for (final f in feeds) { addTearDown(f.dispose); }
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CameraFeedScreen(feedsOverride: feeds))));
    await tester.pump();
    await tester.pump();
    // List up top, undeployed = no tile.
    expect(find.textContaining('DEACTIVATED'), findsNWidgets(2));
    expect(find.byKey(const ValueKey('tile-uvc:1')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('activate-uvc:1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('tile-uvc:1')), findsOneWidget);
    expect(find.byKey(const ValueKey('tile-uvc:2')), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('camera_tile_active_v1'), ['uvc:1']);
    // Restart: active tile reloads, other stays undeployed.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CameraFeedScreen(feedsOverride: feeds))));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('tile-uvc:1')), findsOneWidget);
    expect(find.byKey(const ValueKey('tile-uvc:2')), findsNothing);
    // Deactivate from list.
    await tester.tap(find.byKey(const ValueKey('activate-uvc:1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('tile-uvc:1')), findsNothing);
    expect(prefs.getStringList('camera_tile_active_v1'), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Sensors: Camera and Drone are separate cards/screens',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await experimentalSensors.set(false);
    final state = AppState();
    addTearDown(state.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildDarkTheme(),
      home: Scaffold(body: SensorsScreen(state: state)),
    ));
    await tester.pump();
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Drone'), findsOneWidget);
    expect(
        find.textContaining('Universal USB cameras'), findsOneWidget);
    expect(find.textContaining('pick its camera feeds'), findsOneWidget);
    // Camera card opens its sensor sheet first (Dec 16: on/off +
    // settings on card click); OPEN INSTRUMENT goes to the camera
    // split-screen, NOT the drone.
    await tester.tap(find.text('Camera'));
    await tester.pumpAndSettle();
    expect(find.text('CAMERA'), findsOneWidget);
    expect(find.text('OPEN INSTRUMENT'), findsOneWidget);
    expect(find.byType(CameraFeedScreen), findsNothing);
    await tester.tap(find.text('OPEN INSTRUMENT'));
    await tester.pumpAndSettle();
    expect(find.text('CAMERA'), findsOneWidget);
    expect(find.byType(CameraFeedScreen), findsOneWidget);
    // Dispose tree + run out the hub teardown grace timer.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  });
}
