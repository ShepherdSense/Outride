/// Full-duplex voice-call mode for ASK OUTRIDE (Jeremy, Dec 11,
/// 2026: "like talking to Roscoe" — tap the phone, mic stays
/// alive, speak naturally, barge in while it talks).
///
/// Pipeline: continuous 16 kHz mono PCM capture (`record`
/// startStream, echoCancel/noiseSuppress requested) -> energy
/// VAD with adaptive noise floor + silence endpointing ->
/// Whisper tiny.en per utterance (same model/transcriber as
/// tap-to-talk) -> transcript handed to the chat controller,
/// whose spoken reply plays while capture keeps running.
///
/// Barge-in: while TTS playback is active the VAD threshold is
/// raised (ducked) and speech must sustain longer to trigger;
/// when it does, [VoiceCallSession.onBargeIn] fires so the page
/// stops playback and the utterance takes the turn.
///
/// Echo honesty: there is no true acoustic echo cancellation
/// guarantee on Windows here (`record_windows` may ignore the
/// echoCancel flag). Two practical guards keep the app from
/// transcribing itself: the raised ducked threshold during
/// playback, and an echo-transcript filter that discards an
/// utterance whose words mostly match the reply just spoken.
/// With speakers loud and the mic close, echo can still win
/// sometimes; a headset makes barge-in clean. That limit is
/// stated to the operator, not hidden.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'chat_voice_input_whisper.dart';

/// Call states the UI shows.
enum VoiceCallState { idle, listening, hearing, transcribing }

/// Energy VAD + endpointer. Pure Dart, frame-fed, unit-testable.
///
/// Feed 20 ms frames of mono Float32 at [sampleRate]. Events:
/// [onSpeechStart] when speech is confirmed, [onUtterance] with
/// the full utterance samples (including a short pre-roll) when
/// trailing silence endpoints it.
class EnergyVad {
  EnergyVad({
    this.sampleRate = whisperSampleRate,
    this.onSpeechStart,
    this.onUtterance,
  });

  final int sampleRate;
  final void Function()? onSpeechStart;
  final void Function(Float32List samples)? onUtterance;

  /// True while TTS playback is active: threshold rises and
  /// speech must sustain longer (barge-in vs speaker echo).
  bool ducked = false;

  static const int _frameMs = 20;
  int get _frameSamples => sampleRate * _frameMs ~/ 1000;

  double _noiseFloor = 0.004;
  bool _inSpeech = false;
  int _speechFrames = 0;
  int _silenceFrames = 0;
  final List<double> _preRoll = [];
  final List<double> _utterance = [];
  final List<double> _pending = [];

  bool get inSpeech => _inSpeech;

  /// Current speech threshold (RMS). Normal: well above the
  /// adaptive floor. Ducked (TTS playing): much higher, so
  /// speaker echo at conversational level does not trigger,
  /// but a real voice close to the mic does.
  double get threshold {
    final base = math.max(0.012, _noiseFloor * 3.5);
    return ducked ? math.max(0.045, base * 3.0) : base;
  }

  int get _confirmFrames => ducked ? 12 : 6; // 240 ms / 120 ms
  static const int _endpointSilenceFrames = 35; // 700 ms
  static const int _minUtteranceFrames = 15; // 300 ms of speech
  static const int _maxUtteranceFrames = 1500; // 30 s hard cap
  static const int _preRollFrames = 15; // 300 ms

  void reset() {
    _inSpeech = false;
    _speechFrames = 0;
    _silenceFrames = 0;
    _preRoll.clear();
    _utterance.clear();
    _pending.clear();
  }

  /// Feed raw samples (any length; framed internally).
  void feed(Float32List samples) {
    _pending.addAll(samples);
    while (_pending.length >= _frameSamples) {
      final frame = _pending.sublist(0, _frameSamples);
      _pending.removeRange(0, _frameSamples);
      _feedFrame(frame);
    }
  }

  void _feedFrame(List<double> frame) {
    var sum = 0.0;
    for (final v in frame) {
      sum += v * v;
    }
    final rms = math.sqrt(sum / frame.length);
    final loud = rms > threshold;

    if (!_inSpeech) {
      // Track the room when nobody is talking (not while ducked:
      // TTS echo would raise the floor and deafen the call).
      if (!ducked && !loud) {
        _noiseFloor = _noiseFloor * 0.95 + rms * 0.05;
      }
      _preRoll.addAll(frame);
      final preRollCap = _preRollFrames * _frameSamples;
      if (_preRoll.length > preRollCap) {
        _preRoll.removeRange(0, _preRoll.length - preRollCap);
      }
      if (loud) {
        _speechFrames++;
        if (_speechFrames >= _confirmFrames) {
          _inSpeech = true;
          _silenceFrames = 0;
          _utterance
            ..clear()
            ..addAll(_preRoll);
          onSpeechStart?.call();
        }
      } else {
        _speechFrames = 0;
      }
      return;
    }

    // In speech.
    _utterance.addAll(frame);
    if (loud) {
      _speechFrames++;
      _silenceFrames = 0;
    } else {
      _silenceFrames++;
    }
    final utteranceFrames = _utterance.length ~/ _frameSamples;
    if (_silenceFrames >= _endpointSilenceFrames ||
        utteranceFrames >= _maxUtteranceFrames) {
      final speechFrames = _speechFrames;
      final samples = Float32List.fromList(_utterance);
      final capped = utteranceFrames >= _maxUtteranceFrames &&
          _silenceFrames < _endpointSilenceFrames;
      _inSpeech = false;
      _speechFrames = 0;
      _silenceFrames = 0;
      _utterance.clear();
      _preRoll.clear();
      if (capped) {
        // Continuous speech hit the cap: seed the next utterance
        // with the tail so the seam words are not lost.
        final cap = _preRollFrames * _frameSamples;
        final start = samples.length > cap ? samples.length - cap : 0;
        _preRoll.addAll(samples.sublist(start));
      }
      if (speechFrames >= _minUtteranceFrames) {
        onUtterance?.call(samples);
      }
    }
  }
}

/// True when [transcript] mostly matches [spokenText] — the app
/// hearing its own TTS through the speakers. Word-overlap based;
/// a real interjection ("wait, stop") shares few words with the
/// reply and passes.
bool isEchoTranscript(String transcript, String spokenText) {
  Set<String> words(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r"[^a-z0-9' ]"), ' ')
      .split(RegExp(r'\s+'))
      .where((w) => w.length > 2)
      .toSet();
  final heard = words(transcript);
  if (heard.length < 4) return false;
  final spoken = words(spokenText);
  if (spoken.isEmpty) return false;
  final overlap = heard.intersection(spoken).length;
  return overlap / heard.length >= 0.6;
}

/// Capture seam so tests can substitute a fake microphone stream.
abstract class CallRecorder {
  Future<bool> hasPermission();
  Future<Stream<Uint8List>> startStream();
  Future<void> stop();
}

class _RecordCallRecorder implements CallRecorder {
  final AudioRecorder _recorder = AudioRecorder();

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<Stream<Uint8List>> startStream() {
    return _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: whisperSampleRate,
        numChannels: 1,
        echoCancel: true,
        noiseSuppress: true,
        autoGain: true,
      ),
    );
  }

  @override
  Future<void> stop() => _recorder.stop();
}

/// One voice call: continuous capture, VAD endpointing, Whisper
/// per utterance. The page owns TTS playback and tells the
/// session when playback is active ([setPlaybackActive]) so
/// barge-in detection ducks correctly.
class VoiceCallSession {
  VoiceCallSession({
    CallRecorder? recorder,
    WhisperTranscriber? transcriber,
    Directory? whisperModelDir,
    required this.onUtterance,
    required this.onBargeIn,
    required this.onStateChanged,
    this.onEchoDiscarded,
  })  : _recorder = recorder ?? _RecordCallRecorder(),
        _transcriber = transcriber ?? transcribeWhisperSamples,
        _injectedModelDir = whisperModelDir;

  /// A finished, non-echo transcript from the operator.
  final void Function(String text) onUtterance;

  /// The operator started speaking over TTS playback: stop the
  /// reply now; their utterance will follow via [onUtterance].
  final void Function() onBargeIn;

  final void Function(VoiceCallState state) onStateChanged;

  /// An utterance was discarded as the app hearing its own TTS.
  /// Surfaced so the operator knows why nothing happened.
  final void Function()? onEchoDiscarded;

  final CallRecorder _recorder;
  final WhisperTranscriber _transcriber;
  final Directory? _injectedModelDir;

  EnergyVad? _vad;
  StreamSubscription<Uint8List>? _sub;
  Directory? _modelDir;
  bool _active = false;
  bool _starting = false;
  int _generation = 0;
  bool _playbackActive = false;
  String _lastSpokenText = '';
  DateTime? _echoFilterUntil;
  int _transcribing = 0;

  bool get active => _active;
  bool get starting => _starting;

  VoiceCallState get state {
    if (!_active) return VoiceCallState.idle;
    if (_vad?.inSpeech ?? false) return VoiceCallState.hearing;
    if (_transcribing > 0) return VoiceCallState.transcribing;
    return VoiceCallState.listening;
  }

  void _emitState() => onStateChanged(state);

  /// Tell the session TTS playback started/stopped, and what is
  /// being spoken (for the echo-transcript filter).
  void setPlaybackActive(bool active, {String spokenText = ''}) {
    _playbackActive = active;
    if (active) {
      if (spokenText.isNotEmpty) _lastSpokenText = spokenText;
      _echoFilterUntil = null;
      // Already mid-utterance when playback starts: that IS a
      // barge-in, even though no speech-start edge will fire.
      if (_vad?.inSpeech ?? false) onBargeIn();
    } else {
      // Echo filter lives only for playback + a short tail, so
      // repeating the reply's words minutes later is not eaten.
      _echoFilterUntil = DateTime.now().add(const Duration(seconds: 4));
    }
    _vad?.ducked = active;
  }

  Future<Directory> _resolveModelDir() async {
    if (_modelDir != null) return _modelDir!;
    if (_injectedModelDir != null) {
      return _modelDir = _injectedModelDir;
    }
    final docs = await getApplicationDocumentsDirectory();
    return _modelDir = Directory('${docs.path}/whisper');
  }

  /// Start the call. Returns false (honestly, no fake listening)
  /// when the mic or the Whisper model is unavailable.
  Future<bool> start() async {
    if (_active) return true;
    if (_starting) return false;
    _starting = true;
    final gen = _generation;
    bool cancelled() => gen != _generation;
    try {
      final dir = await _resolveModelDir();
      if (cancelled()) return false;
      if (!whisperModelFilesPresent(dir)) {
        debugPrint('Voice call: Whisper model not installed');
        return false;
      }
      if (!await _recorder.hasPermission()) {
        debugPrint('Voice call: microphone permission denied');
        return false;
      }
      if (cancelled()) return false;
      _vad = EnergyVad(
        onSpeechStart: () {
          if (_playbackActive) onBargeIn();
          _emitState();
        },
        onUtterance: (samples) => unawaited(_transcribe(samples)),
      );
      final stream = await _recorder.startStream();
      if (cancelled()) {
        // Hung up / tab left while starting: mic must not leak.
        try {
          await _recorder.stop();
        } catch (_) {}
        return false;
      }
      _active = true;
      _sub = stream.listen(
        (chunk) {
          final samples = pcm16ToFloat32(chunk);
          if (samples.isNotEmpty) _vad?.feed(samples);
        },
        onError: (Object e) =>
            debugPrint('Voice call: capture stream error: $e'),
      );
      _emitState();
      return true;
    } catch (e) {
      debugPrint('Voice call: start failed: $e');
      _active = false;
      return false;
    } finally {
      _starting = false;
    }
  }

  Future<void> _transcribe(Float32List samples) async {
    _transcribing++;
    _emitState();
    try {
      final dir = await _resolveModelDir();
      final text = (await _transcriber(samples, dir)
              .timeout(const Duration(seconds: 60)))
          .trim();
      if (!_active || text.isEmpty) return;
      final echoWindowOpen = _playbackActive ||
          (_echoFilterUntil != null &&
              DateTime.now().isBefore(_echoFilterUntil!));
      if (echoWindowOpen && isEchoTranscript(text, _lastSpokenText)) {
        debugPrint('Voice call: discarded echo transcript: "$text"');
        onEchoDiscarded?.call();
        return;
      }
      onUtterance(text);
    } catch (e) {
      debugPrint('Voice call: transcription failed: $e');
    } finally {
      _transcribing--;
      _emitState();
    }
  }

  /// Hang up: capture stops, VAD resets. Safe to call twice.
  Future<void> stop() async {
    // Cancel an in-flight start too: leaving the AI tab during
    // start must guarantee the mic ends up off.
    _generation++;
    _playbackActive = false;
    _lastSpokenText = '';
    _echoFilterUntil = null;
    if (!_active) {
      _emitState();
      return;
    }
    _active = false;
    await _sub?.cancel();
    _sub = null;
    _vad?.reset();
    _vad = null;
    try {
      await _recorder.stop();
    } catch (_) {}
    _emitState();
  }
}

/// PCM16 little-endian bytes -> mono Float32 in [-1, 1].
Float32List pcm16ToFloat32(Uint8List bytes) {
  final frames = bytes.length ~/ 2;
  final out = Float32List(frames);
  final data = ByteData.sublistView(bytes);
  for (var i = 0; i < frames; i++) {
    out[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}
