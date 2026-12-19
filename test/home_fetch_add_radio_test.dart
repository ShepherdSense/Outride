import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/screens/radios_networks_screen.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

/// Verifies the LR20/Fetch rebased fix end-to-end in the UI: picking
/// FETCH in the Add Radio form with a BLANK address adds FETCH +
/// SENSOR BUS. On the released v0.32.0 line this exact tap showed
/// "Enter the radio address (IP)" and added nothing (no
/// `addresslessDriverIds` on that line — verified by reading the git
/// objects at 04c4cb0), which is the "no setting to turn on a Fetch
/// ball" report. This test pins the fixed behaviour on the rebased
/// line (1154583) so it cannot regress silently.
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
    });
  });

  Future<void> pumpScreen(WidgetTester tester, AppState state) async {
    tester.view.physicalSize = const Size(360, 4800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: Scaffold(body: RadiosNetworksScreen(state: state)),
      ),
    );
    await tester.pump();
  }

  testWidgets('pick FETCH, blank address, Add radio → FETCH + SENSOR BUS',
      (tester) async {
    final state = AppState();
    addTearDown(state.dispose);
    await pumpScreen(tester, state);
    expect(find.text('NO RADIOS CONFIGURED.'), findsOneWidget);

    // Pick FETCH in the DRIVER dropdown (default is SILVUS).
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('FETCH (throwable sensor ball)').last);
    await tester.pump();
    // The form says no address is needed for listeners.
    expect(find.textContaining('NO ADDRESS NEEDED'), findsOneWidget);

    // Blank address on purpose: FETCH listens, it never dials.
    await tester.tap(find.text('Add radio'));
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(
      state.radioConfigs.where((c) => c.driverId == 'fetch').length,
      1,
    );
    expect(
      state.radioConfigs.where((c) => c.driverId == 'sensor').length,
      1,
    );
    expect(find.textContaining('FETCH added.'), findsOneWidget);
    expect(find.textContaining('SENSOR BUS added too'), findsOneWidget);

    // Adding FETCH again is a second ball: FETCH 2, SENSOR BUS
    // still 1. The second snackbar queues behind the first one's
    // 4 s duration, so settle past it (a single long pump does not
    // drain the ScaffoldMessenger queue).
    await tester.tap(find.text('Add radio'));
    await tester.pumpAndSettle(const Duration(seconds: 6));
    expect(
      state.radioConfigs.where((c) => c.driverId == 'fetch').length,
      2,
    );
    expect(
      state.radioConfigs.where((c) => c.driverId == 'sensor').length,
      1,
    );
    expect(find.textContaining('FETCH added.'), findsOneWidget);
    expect(find.textContaining('SENSOR BUS added too'), findsNothing);
    // Dispose in-body: the binding's timer check runs before
    // tearDowns (see home_device_list_test.dart).
    state.dispose();
  });

  testWidgets('address-requiring drivers still need an address',
      (tester) async {
    final state = AppState();
    addTearDown(state.dispose);
    await pumpScreen(tester, state);
    // Default driver is SILVUS; blank address must still be rejected.
    await tester.tap(find.text('Add radio'));
    await tester.pump();
    expect(state.radioConfigs, isEmpty);
    expect(find.textContaining('Enter the radio address'), findsOneWidget);
    state.dispose();
  });
}
