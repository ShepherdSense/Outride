/// Voice input for the chat harness.
///
/// Windows uses on-device Whisper tiny.en via sherpa-onnx
/// ([WhisperVoiceInput], chat_voice_input_whisper.dart): live
/// testing Dec 11, 2026 proved the legacy Windows path
/// (`speech_to_text_windows` -> SAPI 5 dictation) hears the mic but
/// swaps words. Other platforms keep the OS speech recognizer
/// behind the `speech_to_text` plugin (Android SpeechRecognizer).
/// Either way the app adds no cloud STT service and sends audio
/// nowhere itself; Whisper's only network use is its one-time
/// model download.
///
/// Every implementation treats failure as "unavailable": the mic
/// button stays, but tapping it reports voice input as unavailable
/// on that machine instead of faking a transcript. See
/// docs/chat-harness.md.
library;

import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

import 'chat_voice_input_whisper.dart';

/// The platform-default voice input: Whisper on Windows, the OS
/// recognizer elsewhere.
ChatVoiceInput defaultChatVoiceInput() {
  if (defaultTargetPlatform == TargetPlatform.windows) {
    return WhisperVoiceInput();
  }
  return SpeechToTextVoiceInput();
}

/// Thin seam so the page and tests can substitute a fake.
abstract class ChatVoiceInput {
  /// True after a successful [initialize]; false when the platform
  /// has no recognizer (or init failed). Never throws.
  bool get available;

  bool get listening;

  Future<bool> initialize();

  /// Listen once. [onResult] fires for partial and final results;
  /// [finalResult] true means the recognizer finished the phrase.
  /// [timeoutSecs] bounds the listen window (autopilot-managed).
  Future<void> startListening({
    required void Function(String text, bool finalResult) onResult,
    required double timeoutSecs,
  });

  Future<void> stop();
}

/// speech_to_text implementation.
class SpeechToTextVoiceInput implements ChatVoiceInput {
  SpeechToTextVoiceInput({stt.SpeechToText? engine})
      : _engine = engine ?? stt.SpeechToText();

  final stt.SpeechToText _engine;
  bool _available = false;

  @override
  bool get available => _available;

  @override
  bool get listening {
    try {
      return _engine.isListening;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> initialize() async {
    try {
      _available = await _engine.initialize(
        onError: (e) => debugPrint('Chat voice: recognizer error: $e'),
        onStatus: (s) => debugPrint('Chat voice: status $s'),
      );
    } catch (e) {
      debugPrint('Chat voice: initialize failed: $e');
      _available = false;
    }
    return _available;
  }

  @override
  Future<void> startListening({
    required void Function(String text, bool finalResult) onResult,
    required double timeoutSecs,
  }) async {
    if (!_available) return;
    try {
      await _engine.listen(
        onResult: (SpeechRecognitionResult result) =>
            onResult(result.recognizedWords, result.finalResult),
        listenOptions: stt.SpeechListenOptions(
          partialResults: true,
          listenFor: Duration(seconds: timeoutSecs.round()),
          localeId: 'en-US',
          listenMode: stt.ListenMode.confirmation,
        ),
      );
    } catch (e) {
      debugPrint('Chat voice: listen failed: $e');
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _engine.stop();
    } catch (_) {}
  }
}

/// Always-unavailable input (unsupported platform, tests). The mic
/// button reports this honestly instead of pretending to listen.
class UnavailableVoiceInput implements ChatVoiceInput {
  @override
  bool get available => false;

  @override
  bool get listening => false;

  @override
  Future<bool> initialize() async => false;

  @override
  Future<void> startListening({
    required void Function(String text, bool finalResult) onResult,
    required double timeoutSecs,
  }) async {}

  @override
  Future<void> stop() async {}
}
