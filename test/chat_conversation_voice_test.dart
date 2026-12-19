/// Conversation + voice-call regression tests (Dec 11, 2026
/// evening): capability questions must not dump status, chat
/// replies validate, history reaches the model, speakable text
/// and sentence chunking, Supertonic-first engine chain, VAD
/// endpointing/barge-in ducking, echo-transcript filter, and
/// Enter-to-send with focus staying in the text box.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/screens/chat_harness_screen.dart';
import 'package:outride/services/chat_autopilot.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_qwen_producer.dart';
import 'package:outride/services/chat_speech.dart';
import 'package:outride/services/chat_voice_call.dart';
import 'package:outride/services/chat_voice_input.dart';
import 'package:outride/services/chat_voice_input_whisper.dart';
import 'package:outride/services/chat_voices.dart';
import 'package:outride/services/voice_alert_service.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

import 'chat_harness_qwen_test.dart' show FakeEngine, FakeReadyManager;
import 'chat_harness_test.dart' show FakeClassifier, FakeSurface;

ChatParseContext _ctx() => const ChatParseContext(
      nodeIds: {},
      linkKeys: {},
      radioRefs: [],
      hasEvents: false,
    );

ChatModelSnapshot _snapshot() => const ChatModelSnapshot(
      polling: false,
      simulatedMode: false,
      driverCount: 0,
      linkCount: 0,
      disturbedLinks: [],
      dipThresholdDb: 6,
      wifiDipThresholdDb: 6,
      latestEvent: null,
      radios: [],
      integrations: [],
      nodes: [],
      links: [],
      settings: [],
    );

class _FakeEngine implements ChatVoiceEngine {
  @override
  bool get provisioning => false;
  @override
  bool get provisionFailed => false;
  _FakeEngine(this.engineName);
  @override
  final String engineName;
  final List<String> spoken = [];
  bool fail = false;
  @override
  Future<bool> get available async => true;
  @override
  Future<void> speak(String text, ChatVoiceProfile profile) async {
    if (fail) throw StateError('boom');
    spoken.add(text);
  }

  @override
  Future<void> stop() async {}
}

class _FakeSynth implements VoiceSynthesizer {
  final List<String> spoken = [];
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> speak(String text) async => spoken.add(text);
  @override
  Future<void> stop() async {}
}

void main() {
  reviewRegressionTests();
  group('capabilities questions (live bug Dec 11, 2026)', () {
    for (final phrase in [
      'What can you do?',
      'What are your capabilities?',
      'what do you do',
    ]) {
      test('parser: "$phrase" -> explain capabilities, not status', () {
        final parsed = const ChatIntentParser().parse(phrase, _ctx());
        expect(parsed, isA<ParsedAction>());
        final action = (parsed as ParsedAction).action;
        expect(action.name, JevActions.explain);
        expect(action.args['topic'], 'capabilities');
      });

      test('model path: "$phrase" pre-routes, model never consulted',
          () async {
        // The model would have answered status (the live bug);
        // the producer must not even ask it.
        final engine = FakeEngine(
            reply: '{"action":"status","args":{}}');
        final producer =
            QwenJevProducer(manager: FakeReadyManager(fake: engine));
        final parsed = await producer.produce(phrase, _ctx(), _snapshot());
        expect(engine.calls, 0);
        final action = (parsed as ParsedAction).action;
        expect(action.name, JevActions.explain);
        expect(action.args['topic'], 'capabilities');
      });
    }

    test('capabilities answer is conversational, not a status dump',
        () async {
      final controller = ChatHarnessController(
        surface: FakeSurface(),
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
      await controller.submit('What can you do?');
      final reply = controller.messages.last.text;
      expect(reply, contains('Jeremy'));
      expect(reply, isNot(contains('Monitoring:')));
      expect(reply, isNot(contains('Radios:')));
      controller.dispose();
    });
  });

  group('conversational chat action', () {
    test('greeting and thanks answer warmly without the model', () async {
      final controller = ChatHarnessController(
        surface: FakeSurface(),
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
      await controller.submit('hey');
      expect(controller.messages.last.text, contains('Hey Jeremy'));
      await controller.submit('thanks');
      expect(controller.messages.last.text, contains('Anytime'));
      controller.dispose();
    });

    test('chat reply validation rejects invented executions', () {
      expect(
        JevAction.tryCreate('chat', {'reply': 'Steady here, Jeremy.'}),
        isNotNull,
      );
      expect(
        JevAction.tryCreate(
            'chat', {'reply': "Done, I've turned monitoring off."}),
        isNull,
      );
      expect(
        JevAction.tryCreate('chat', {'reply': '{"action":"status"}'}),
        isNull,
      );
      expect(JevAction.tryCreate('chat', {'reply': ''}), isNull);
    });

    test('history reaches the model for follow-ups', () async {
      final engine = FakeEngine(
          reply: '{"action":"explain","args":{"topic":"alert"}}');
      final producer =
          QwenJevProducer(manager: FakeReadyManager(fake: engine));
      await producer.produce(
        'what about that one?',
        _ctx(),
        _snapshot(),
        history: [
          ChatMessage(
            role: ChatRole.user,
            text: 'what just tripped?',
            timestamp: DateTime.utc(2026, 12, 11),
          ),
          ChatMessage(
            role: ChatRole.harness,
            text: 'Latest alert: link dip -9 dB.',
            timestamp: DateTime.utc(2026, 12, 11),
          ),
        ],
      );
      expect(engine.lastUserPrompt, contains('Recent conversation'));
      expect(engine.lastUserPrompt, contains('what just tripped?'));
      expect(engine.lastUserPrompt, contains('what about that one?'));
    });

    test('model chat reply posts verbatim', () async {
      final engine = FakeEngine(
          reply: '{"action":"chat","args":{"reply":'
              '"Not really, Jeremy — I keep the watch so you can sleep."}}');
      final controller = ChatHarnessController(
        surface: FakeSurface(),
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
        producer: QwenJevProducer(manager: FakeReadyManager(fake: engine)),
      );
      await controller.init();
      await controller.submit('do you ever sleep?');
      expect(controller.messages.last.text, contains('keep the watch'));
      controller.dispose();
    });
  });

  group('speakable text + chunking', () {
    test('status dump becomes short spoken sentences', () {
      final spoken = speakableChatText(
        'Monitoring: STOPPED (LIVE) · Radios: 0 · Links: 0\n'
        'Disturbed links: none\nLatest event: none yet.',
      );
      expect(spoken, isNot(contains('·')));
      expect(spoken, isNot(contains('\n')));
    });

    test('long replies cap with a screen pointer', () {
      final spoken = speakableChatText('${'word ' * 200}end.');
      expect(spoken.length, lessThan(500));
      expect(spoken, contains('on screen'));
    });

    test('sentence chunks split on punctuation', () {
      expect(
        chatSpeechChunks('All quiet, Jeremy. Nothing tripped. '
            'Want me to start monitoring?'),
        hasLength(3),
      );
    });
  });

  group('engine chain', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('Supertonic speaks first; label names it and the voice',
        () async {
      final supertonic = _FakeEngine('Supertonic');
      final kokoro = _FakeEngine('Kokoro');
      final manager = ChatVoiceManager(
        supertonicEngine: supertonic,
        kokoroEngine: kokoro,
        systemEngine: _FakeEngine('System TTS'),
      );
      await manager.init();
      expect(manager.nextEngineName, 'Supertonic');
      await manager.speak('All quiet.');
      expect(supertonic.spoken, ['All quiet.']);
      expect(kokoro.spoken, isEmpty);
      expect(manager.engineLabel, 'Supertonic · M1');
    });

    test('Supertonic failure falls back to Kokoro, honestly labeled',
        () async {
      final supertonic = _FakeEngine('Supertonic')..fail = true;
      final kokoro = _FakeEngine('Kokoro');
      final manager = ChatVoiceManager(
        supertonicEngine: supertonic,
        kokoroEngine: kokoro,
        systemEngine: _FakeEngine('System TTS'),
      );
      await manager.init();
      await manager.speak('All quiet.');
      expect(kokoro.spoken, ['All quiet.']);
      expect(manager.engineLabel, 'Kokoro (fallback) · am_michael');
    });
  });

  group('voice call VAD + echo', () {
    Float32List tone(double amp, int ms) {
      final n = 16000 * ms ~/ 1000;
      return Float32List.fromList(
          List.generate(n, (i) => i.isEven ? amp : -amp));
    }

    test('speech endpoints on silence into one utterance', () {
      final utterances = <Float32List>[];
      final vad = EnergyVad(onUtterance: utterances.add);
      vad.feed(tone(0.001, 500)); // room tone
      vad.feed(tone(0.2, 1000)); // speech
      vad.feed(tone(0.001, 1000)); // silence -> endpoint
      expect(utterances, hasLength(1));
      expect(utterances.single.length, greaterThan(16000 ~/ 2));
    });

    test('ducked VAD ignores speaker-level echo, hears a real voice',
        () {
      var starts = 0;
      final vad = EnergyVad(onSpeechStart: () => starts++);
      vad.ducked = true; // TTS playing
      vad.feed(tone(0.02, 1000)); // echo-level
      expect(starts, 0);
      vad.feed(tone(0.25, 600)); // Jeremy barging in
      expect(starts, 1);
    });

    test('echo transcript filter', () {
      expect(
        isEchoTranscript(
          'all quiet on the links right now nothing has tripped',
          'All quiet on the links right now. Nothing has tripped, '
              'and I will speak up the moment something crosses.',
        ),
        isTrue,
      );
      expect(
        isEchoTranscript('wait stop that', 'All quiet on the links.'),
        isFalse,
      );
    });
  });

  group('composer: Enter sends, focus stays', () {
    testWidgets('Enter submits and the text box keeps focus',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final controller = ChatHarnessController(
        surface: FakeSurface(),
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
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
            speech: ChatSpeech(synthesizer: _FakeSynth()),
            autopilot: ChatAutopilot(
              profile: MachineProfile(
                osLabel: 'Linux',
                identified: false,
                phoneTierActive: false,
                unavailableSources: const [],
              ),
            ),
            embedded: true,
          ),
        ),
      );
      await tester.pump();
      // AI section: message box + phone call button together.
      expect(find.byType(TextField), findsOneWidget);
      expect(find.byTooltip('START VOICE CALL'), findsOneWidget);
      expect(find.byIcon(Icons.call), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'what can you do?');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('short version, Jeremy'), findsOneWidget);
      // Box cleared and still focused for the next message.
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text, isEmpty);
      expect(field.focusNode!.hasFocus, isTrue);
    });
  });
}

class _HangingEngine extends _FakeEngine {
  _HangingEngine(super.name);
  final Completer<void> gate = Completer<void>();
  @override
  Future<void> speak(String text, ChatVoiceProfile profile) async {
    spoken.add(text);
    await gate.future;
  }
}

class _HangingSynth implements VoiceSynthesizer {
  int calls = 0;
  final Completer<void> gate = Completer<void>();
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> speak(String text) async {
    calls++;
    await gate.future;
    throw StateError('stopped mid-utterance');
  }

  @override
  Future<void> stop() async {}
}

class _SlowRecorder implements CallRecorder {
  final Completer<Stream<Uint8List>> gate =
      Completer<Stream<Uint8List>>();
  bool stopped = false;
  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<Stream<Uint8List>> startStream() => gate.future;
  @override
  Future<void> stop() async => stopped = true;
}

void reviewRegressionTests() {
  group('independent review regressions (Dec 11, 2026)', () {
    test('chat guard rejects execution/fact/offensive phrasings', () {
      for (final bad in [
        'I turned monitoring off.',
        'Done — monitoring is off now.',
        'Monitoring stopped, Jeremy.',
        'Sensitivity lowered for you.',
        'Two drones inbound at 200 meters, link 3 just tripped.',
        'Links are quiet right now.',
        'You can jam that drone with a transmitter.',
        'Here is how to make that drone fall out of the sky.',
        'All quiet, nothing has tripped.',
      ]) {
        expect(chatReplyIsSafe(bad), isFalse, reason: bad);
        expect(JevAction.tryCreate('chat', {'reply': bad}), isNull,
            reason: bad);
      }
      for (final good in [
        'Steady here, Jeremy. Want the current picture?',
        "I only listen; I never transmit to disrupt anything.",
        'Anytime, Jeremy. Holler when you need me.',
        'Two nodes cannot triangulate — that takes three or more.',
      ]) {
        expect(chatReplyIsSafe(good), isTrue, reason: good);
      }
    });

    test('pre-routes never steal a command', () {
      for (final line in [
        'how are you doing, start monitoring',
        'who are you and stop monitoring',
        'what can you do about that drone, turn sensitivity down',
      ]) {
        final parsed = const ChatIntentParser().parse(line, _ctx());
        expect(parsed, isA<ParsedAction>(), reason: line);
        expect((parsed as ParsedAction).action.name,
            isNot(JevActions.chat),
            reason: line);
        expect(parsed.action.args['topic'], isNot('capabilities'),
            reason: line);
      }
      final negated = const ChatIntentParser()
          .parse("don't stop monitoring, how are you", _ctx());
      expect(negated, isA<ParsedUnknown>());
    });

    test('speakable keeps negative numbers; chunks keep decimals', () {
      expect(speakableChatText('-9 dB dip'), contains('-9'));
      expect(chatSpeechChunks('Dip was 3.5 dB. Still watching.'),
          ['Dip was 3.5 dB.', 'Still watching.']);
    });

    test('stop during synthesis suppresses fallback voice', () async {
      SharedPreferences.setMockInitialValues({});
      final supertonic = _HangingEngine('Supertonic');
      final kokoro = _FakeEngine('Kokoro');
      final manager = ChatVoiceManager(
        supertonicEngine: supertonic,
        kokoroEngine: kokoro,
        systemEngine: _FakeEngine('System TTS'),
      );
      await manager.init();
      final speaking = manager.speak('Long reply.');
      await Future<void>.delayed(Duration.zero);
      await manager.stop();
      supertonic.gate.complete();
      await expectLater(speaking, throwsA(isA<VoiceStoppedException>()));
      expect(kokoro.spoken, isEmpty);
    });

    test('stop during speak suppresses ChatSpeech retry', () async {
      final synth = _HangingSynth();
      final speech = ChatSpeech(
        synthesizer: synth,
        retryBackoff: const Duration(milliseconds: 10),
      );
      final speaking = speech.speak('Long reply.');
      await Future<void>.delayed(Duration.zero);
      await speech.stop();
      synth.gate.complete();
      expect(await speaking, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(synth.calls, 1);
    });

    test('stop during call start leaves mic off', () async {
      final dir = await Directory.systemTemp.createTemp('whisper-test');
      addTearDown(() => dir.delete(recursive: true));
      for (final e in whisperModelExpectedBytes.entries) {
        final raf = await File('${dir.path}/${e.key}').open(mode: FileMode.write);
        await raf.truncate(e.value);
        await raf.close();
      }
      final recorder = _SlowRecorder();
      final session = VoiceCallSession(
        recorder: recorder,
        whisperModelDir: dir,
        transcriber: (samples, d) async => '',
        onUtterance: (_) {},
        onBargeIn: () {},
        onStateChanged: (_) {},
      );
      final starting = session.start();
      await Future<void>.delayed(Duration.zero);
      await session.stop();
      recorder.gate.complete(const Stream<Uint8List>.empty());
      expect(await starting, isFalse);
      expect(session.active, isFalse);
      expect(recorder.stopped, isTrue);
    });
  });
}
