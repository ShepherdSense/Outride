import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/state/app_state.dart';

/// Dec 16, 2026 regression: Jeremy plugged the Fetch in after an
/// Outride relaunch and it never appeared. Bridge was sending,
/// FETCH config was enabled, LIVE mode was on — but polling only
/// ever started from the START button, so no FetchDriver existed
/// and the Fetch tab (which exists only while a ball reports)
/// never opened. Fetch traffic itself must start polling.
Future<void> _flush() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

const _fused = '{"event":"FUSED","mag_g":1.02,"mic_rms":90000,'
    '"mmwave_trip":true,"ble_nearby":9,"wifi_beacons":5}';

void _prefs({required bool simulated, bool fetchEnabled = true}) {
  SharedPreferences.setMockInitialValues({
    'rf_sentry_zmeta_v1': jsonEncode({
      'simulatedMode': simulated,
      'autoConnectSilvusUsb': false,
    }),
    'rf_sentry_radios_v1': jsonEncode([
      {
        'driverId': 'fetch',
        'address': '',
        'label': 'FETCH BALL',
        'enabled': fetchEnabled,
        'pollInterval': 0.25,
      },
      {
        'driverId': 'sensor',
        'address': '',
        'label': 'SENSOR BUS',
        'enabled': true,
        'pollInterval': 0.25,
      },
    ]),
  });
}

void main() {
  test('Fetch traffic auto-starts polling when config exists and '
      'START was never pressed', () async {
    _prefs(simulated: false);
    final state = AppState();
    addTearDown(state.dispose);
    await _flush();
    expect(state.polling, isFalse);
    expect(state.hasFetchDriver, isFalse);

    state.homeDiscovery.datagramForTest(_fused);
    await _flush();

    expect(state.polling, isTrue);
    expect(state.hasFetchDriver, isTrue);
    state.stop();
  });

  test('explicit operator STOP is not undone by Fetch traffic',
      () async {
    _prefs(simulated: false);
    final state = AppState();
    addTearDown(state.dispose);
    await _flush();

    state.homeDiscovery.datagramForTest(_fused);
    await _flush();
    expect(state.polling, isTrue);

    state.stop(operator: true);
    expect(state.polling, isFalse);
    state.homeDiscovery.datagramForTest(_fused);
    await _flush();
    expect(state.polling, isFalse);
  });

  test('disabled FETCH config stays off; simulated mode never '
      'auto-starts', () async {
    _prefs(simulated: false, fetchEnabled: false);
    final disabled = AppState();
    addTearDown(disabled.dispose);
    await _flush();
    disabled.homeDiscovery.datagramForTest(_fused);
    await _flush();
    expect(disabled.polling, isFalse);

    _prefs(simulated: true);
    final sim = AppState();
    addTearDown(sim.dispose);
    await _flush();
    sim.homeDiscovery.datagramForTest(_fused);
    await _flush();
    expect(sim.polling, isFalse);
  });
}
