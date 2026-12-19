/// Chat harness AppState seam tests: the new per-field setters
/// (clamp + persist + notify) and the detector-field persistence
/// fix — dipThreshold / wifiDipThresholdDb / pollInterval /
/// confirmPolls / baselineWindow were settable in Settings but
/// never written to the persisted JSON, so a change was lost on
/// restart. These tests pin the round-trip.
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/services/gps_positioning.dart';
import 'package:outride/services/tripwire_notifications.dart';
import 'package:outride/state/app_state.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('detector setters clamp, persist, and round-trip', () async {
    final state = AppState();
    addTearDown(state.dispose);

    await state.setDipThreshold(9.0);
    expect(state.settings.dipThreshold, 9.0);
    await state.setWifiDipThresholdDb(2.0);
    expect(state.settings.wifiDipThresholdDb, 3.0);
    await state.setConfirmPolls(9);
    expect(state.settings.confirmPolls, 5);
    await state.setBaselineWindow(10);
    expect(state.settings.baselineWindow, 30);
    await state.setPollInterval(0.01);
    expect(state.settings.pollInterval, 0.1);
    await state.setPollInterval(2.5);
    expect(state.settings.pollInterval, 2.5);

    final json = state.settings.toJson();
    expect(json['dipThreshold'], 9.0);
    expect(json['wifiDipThresholdDb'], 3.0);
    expect(json['confirmPolls'], 5);
    expect(json['baselineWindow'], 30);
    expect(json['pollInterval'], 2.5);

    // A fresh settings object restores them from the JSON.
    final restored = AppSettings();
    restored.applyJson(json);
    expect(restored.dipThreshold, 9.0);
    expect(restored.wifiDipThresholdDb, 3.0);
    expect(restored.confirmPolls, 5);
    expect(restored.baselineWindow, 30);
    expect(restored.pollInterval, 2.5);

    // Malformed stored values keep the defaults, never crash;
    // out-of-range numbers clamp.
    final bad = AppSettings();
    bad.applyJson({'dipThreshold': 'high', 'confirmPolls': 'many'});
    expect(bad.dipThreshold, 6.0);
    expect(bad.confirmPolls, 2);
    bad.applyJson({'confirmPolls': 99});
    expect(bad.confirmPolls, 5);
  });

  test('alerts setter is deterministic and deliberately not persisted',
      () async {
    final state = AppState();
    addTearDown(state.dispose);
    expect(state.alertsEnabled, isTrue);
    state.setAlertsEnabled(false);
    expect(state.alertsEnabled, isFalse);
    state.setAlertsEnabled(true);
    expect(state.alertsEnabled, isTrue);
    expect(state.settings.toJson().containsKey('alertsEnabled'), isFalse);
  });

  test('phone-tier and signature toggles persist', () async {
    final state = AppState();
    addTearDown(state.dispose);
    await state.setPhoneTierEnabled(false);
    expect(state.settings.phoneTierEnabled, isFalse);
    await state.setDeviceSignaturesEnabled(true);
    expect(state.settings.deviceSignaturesEnabled, isTrue);
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('rf_sentry_zmeta_v1');
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map<String, dynamic>;
    expect(decoded['phoneTierEnabled'], isFalse);
    expect(decoded['deviceSignaturesEnabled'], isTrue);
  });

  test('GPS origin restore round-trips for chat undo', () async {
    final state = AppState();
    addTearDown(state.dispose);
    expect(state.gpsOrigin, isNull);
    await state.restoreGpsOrigin(GpsOrigin(lat: 35.0, lon: -79.0));
    expect(state.gpsOrigin?.lat, 35.0);
    await state.restoreGpsOrigin(null);
    expect(state.gpsOrigin, isNull);
  });

  test('denied notification permission changes nothing (S12)', () async {
    final state = AppState();
    addTearDown(state.dispose);
    // Grant first, so the value is actually on.
    state.tripwireNotifierForTest = _GrantingNotifier();
    expect(await state.setFetchNotificationsEnabled(true), isTrue);
    expect(state.fetchNotificationsEnabled, isTrue);
    // Now the permission is denied: enabling again must return
    // false WITHOUT flipping the stored value off.
    state.tripwireNotifierForTest = _DenyingNotifier();
    expect(await state.setFetchNotificationsEnabled(true), isFalse);
    expect(state.fetchNotificationsEnabled, isTrue);
    // Turning off never touches permissions and still works.
    expect(await state.setFetchNotificationsEnabled(false), isTrue);
    expect(state.fetchNotificationsEnabled, isFalse);
  });
}

/// A notifier that grants the permission, for the S12 test.
class _GrantingNotifier implements TripwireNotifier {
  @override
  bool get supported => true;

  @override
  Future<bool> ensurePermission() async => true;

  @override
  Future<void> postTripAlert(
      {required String title, required String body}) async {}
}

/// A notifier that denies the permission, for the S12 test.
class _DenyingNotifier implements TripwireNotifier {
  @override
  bool get supported => true;

  @override
  Future<bool> ensurePermission() async => false;

  @override
  Future<void> postTripAlert(
      {required String title, required String body}) async {}
}
