/// ChatSpeech tests: concurrent speaks serialize instead of
/// stopping each other (S17), and a failed speak is retried once
/// after the backoff (S8 wiring for retryBackoffSecs).
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_speech.dart';
import 'package:outride/services/voice_alert_service.dart';

class _SlowSynthesizer implements VoiceSynthesizer {
  final List<String> spoken = [];
  final List<String> stopped = [];

  @override
  Future<void> setSpeechRate(double rate) async {}

  @override
  Future<void> speak(String text) async {
    // Slow enough that a second speak() call lands while this one
    // is still in flight.
    await Future.delayed(const Duration(milliseconds: 50));
    spoken.add(text);
  }

  @override
  Future<void> stop() async {
    stopped.add('stop');
  }
}

class _FlakySynthesizer implements VoiceSynthesizer {
  int attempts = 0;
  int failuresLeft;

  _FlakySynthesizer({required this.failuresLeft});

  @override
  Future<void> setSpeechRate(double rate) async {}

  @override
  Future<void> speak(String text) async {
    attempts++;
    if (failuresLeft > 0) {
      failuresLeft--;
      throw StateError('synth failed');
    }
  }

  @override
  Future<void> stop() async {}
}

void main() {
  test('concurrent speaks queue in order; neither stops the other', () async {
    final synth = _SlowSynthesizer();
    final speech = ChatSpeech(
      synthesizer: synth,
      retryBackoff: Duration.zero,
    );
    final first = speech.speak('first reply');
    final second = speech.speak('second reply');
    expect(await first, isTrue);
    expect(await second, isTrue);
    expect(synth.spoken, ['first reply', 'second reply']);
    // The second call queued behind the first — it never stopped it.
    expect(synth.stopped, isEmpty);
  });

  test('a failed speak is retried once after the backoff', () async {
    final synth = _FlakySynthesizer(failuresLeft: 1);
    var firstSpeakReported = false;
    final speech = ChatSpeech(
      synthesizer: synth,
      retryBackoff: Duration.zero,
      onFirstSpeak: () => firstSpeakReported = true,
    );
    expect(await speech.speak('hello'), isTrue);
    expect(synth.attempts, 2);
    expect(firstSpeakReported, isTrue);
  });

  test('a speak that keeps failing reports false', () async {
    final synth = _FlakySynthesizer(failuresLeft: 99);
    final speech = ChatSpeech(
      synthesizer: synth,
      retryBackoff: Duration.zero,
    );
    expect(await speech.speak('hello'), isFalse);
    // One try + one retry, then an honest false.
    expect(synth.attempts, 2);
  });

  test('empty text speaks nothing', () async {
    final synth = _SlowSynthesizer();
    final speech = ChatSpeech(synthesizer: synth);
    expect(await speech.speak('   '), isFalse);
    expect(synth.spoken, isEmpty);
  });
}
