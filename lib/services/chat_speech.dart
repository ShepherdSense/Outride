/// Spoken replies for the chat harness: a thin `flutter_tts`
/// wrapper (the dependency is already in the tree for voice
/// alerts). Short harness replies only, one at a time; every
/// platform failure is caught and reported as false, never thrown.
///
/// The page owns the speaker on/off toggle; this class owns the
/// engine. The first successful speak is reported back through
/// [onFirstSpeak] so the autopilot can mark the speaker proven for
/// this machine.
///
/// Speaks are SERIALIZED: concurrent calls queue behind the
/// utterance in progress instead of stopping it (two concurrent
/// speaks used to stop each other's utterance while both reported
/// success). A failed speak is retried once after [retryBackoff]
/// — the backoff is wired to the autopilot's retryBackoffSecs by
/// the page.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'chat_voices.dart' show VoiceStoppedException;
import 'voice_alert_service.dart';

class _SpeakRequest {
  _SpeakRequest(this.text, this.generation);
  final String text;
  final int generation;
  final Completer<bool> done = Completer<bool>();
}

class ChatSpeech {
  ChatSpeech({
    VoiceSynthesizer? synthesizer,
    this.onFirstSpeak,
    this.retryBackoff = const Duration(seconds: 5),
  }) : _synthesizer = synthesizer ?? FlutterTtsVoiceSynthesizer();

  final VoiceSynthesizer _synthesizer;
  final VoidCallback? onFirstSpeak;

  /// Backoff before the single retry after a failed speak.
  Duration retryBackoff;

  bool _spokenOnce = false;
  int _generation = 0;
  final List<_SpeakRequest> _queue = [];
  bool _speaking = false;

  /// Speak [text]. Returns true when the engine accepted it (after
  /// one retry on failure). Never throws. Concurrent calls queue
  /// in arrival order; the newest one no longer stops the one
  /// already speaking.
  Future<bool> speak(String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return false;
    final req = _SpeakRequest(clean, _generation);
    _queue.add(req);
    _pump();
    return req.done.future;
  }

  void _pump() {
    if (_speaking) return;
    _speaking = true;
    // The drain runs unawaited; each caller awaits its own
    // request future.
    unawaited(_drain());
  }

  Future<void> _drain() async {
    try {
      while (_queue.isNotEmpty) {
        final req = _queue.removeAt(0);
        req.done.complete(await _speakOnce(req.text, req.generation));
      }
    } finally {
      _speaking = false;
    }
  }

  Future<bool> _speakOnce(String text, int generation) async {
    if (generation != _generation) return false;
    try {
      await _synthesizer.speak(text);
    } on VoiceStoppedException {
      return false; // deliberate interruption — never retry
    } catch (e) {
      if (generation != _generation) return false;
      debugPrint('Chat speech: speak failed: $e');
      // One retry after the backoff; a second failure is honest.
      try {
        await Future.delayed(retryBackoff);
        if (generation != _generation) return false;
        await _synthesizer.speak(text);
      } on VoiceStoppedException {
        return false;
      } catch (e) {
        debugPrint('Chat speech: speak retry failed: $e');
        return false;
      }
    }
    if (generation != _generation) return false;
    if (!_spokenOnce) {
      _spokenOnce = true;
      onFirstSpeak?.call();
    }
    return true;
  }

  Future<void> stop() async {
    _generation++;
    for (final req in _queue) {
      if (!req.done.isCompleted) req.done.complete(false);
    }
    _queue.clear();
    try {
      await _synthesizer.stop();
    } catch (_) {}
  }
}
