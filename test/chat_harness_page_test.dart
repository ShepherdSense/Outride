/// Chat harness page tests: the dedicated chat page opens, sends
/// text, reports an unavailable mic honestly, and undoes.
///
/// The page is pumped with a prebuilt controller (memory store, fake
/// voice/speech) so no file store or platform channel is involved.
/// A second group checks home no longer carries the giant ASK
/// OUTRIDE button (the AI section in nav replaced it).
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/screens/chat_harness_screen.dart';
import 'package:outride/screens/picture_screen.dart';
import 'package:outride/services/chat_autopilot.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_speech.dart';
import 'package:outride/services/chat_voice_input.dart';
import 'package:outride/services/voice_alert_service.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

import 'chat_harness_test.dart' show FakeClassifier, FakeSurface;

class _FakeSynthesizer implements VoiceSynthesizer {
  final List<String> spoken = [];

  @override
  Future<void> setSpeechRate(double rate) async {}

  @override
  Future<void> speak(String text) async {
    spoken.add(text);
  }

  @override
  Future<void> stop() async {}
}

Future<ChatHarnessController> _pageController() async {
  final c = ChatHarnessController(
    surface: FakeSurface(),
    classifier: FakeClassifier(),
    store: MemoryChatHarnessStore(),
    autopilotReport: () async => 'Autopilot changes: none yet.',
  );
  await c.init();
  return c;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('ChatHarnessPage', () {
    testWidgets('sends text, shows the reply, and undoes', (tester) async {
      final controller = await _pageController();
      final synth = _FakeSynthesizer();
      final appState = AppState();
      addTearDown(controller.dispose);
      addTearDown(appState.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatHarnessPage(
            state: appState,
            controller: controller,
            voiceInput: UnavailableVoiceInput(),
            speech: ChatSpeech(synthesizer: synth),
            autopilot: ChatAutopilot(
              profile: MachineProfile(
                osLabel: 'Linux',
                identified: false,
                phoneTierActive: false,
                unavailableSources: const [],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('ASK OUTRIDE'), findsWidgets);
      expect(
        find.textContaining('Hey Jeremy'),
        findsOneWidget,
      );

      // Ask for status.
      await tester.enterText(find.byType(TextField), "what's connected?");
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Monitoring: STOPPED'), findsOneWidget);
      // The spoken reply went to the fake synthesizer.
      expect(synth.spoken, isNotEmpty);

      // A change, then undo from the AppBar.
      await tester.enterText(
        find.byType(TextField),
        'turn the sensitivity down',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Sensitivity down'), findsOneWidget);
      await tester.tap(find.byTooltip('UNDO LAST CHANGE'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Undone'), findsOneWidget);
    });

    testWidgets('phone reports honestly when voice call is unavailable',
        (tester) async {
      final controller = await _pageController();
      final appState = AppState();
      addTearDown(controller.dispose);
      addTearDown(appState.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatHarnessPage(
            state: appState,
            controller: controller,
            voiceInput: UnavailableVoiceInput(),
            speech: ChatSpeech(synthesizer: _FakeSynthesizer()),
            autopilot: ChatAutopilot(
              profile: MachineProfile(
                osLabel: 'Linux',
                identified: false,
                phoneTierActive: false,
                unavailableSources: const [],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('START VOICE CALL'));
      await tester.pump();
      await tester.pump();
      expect(
        find.textContaining('Voice call isn’t available on this machine'),
        findsOneWidget,
      );
    });
  });

  group('home layout', () {
    testWidgets('no giant ASK OUTRIDE button on home', (tester) async {
      tester.view.physicalSize = const Size(360, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: PictureScreen(state: state)),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      // Removed Dec 11, 2026: the AI (chat + voice call) is its
      // own nav section now; home stays calmer. START remains.
      expect(find.text('ASK OUTRIDE'), findsNothing);
      expect(find.text('START'), findsWidgets);
    });
  });
}
