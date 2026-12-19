/// Chat harness voices: the two Kokoro voice profiles (Roscoe-style
/// male default + female with the same feel), the engine seam, the
/// persisted picker, and the manager that routes spoken replies.
///
/// Engine selection rule — Kokoro when its model assets are present
/// AND the engine initialized; otherwise the system TTS engine
/// (`flutter_tts`, already in the tree). Never a crash, never
/// silence without telling the operator which engine is speaking:
/// [ChatVoiceManager.engineLabel] names the engine on every reply,
/// and the chat page shows it in the header line.
///
/// The Kokoro engine itself lives in `chat_voices_kokoro.dart` —
/// it imports `package:kokoro_tts_flutter`, which resolves from
/// the local pub cache (see docs/voices.md). The engine IS wired
/// in: the chat page passes `KokoroVoiceEngine()` to the manager.
/// What is still missing is the 310 MB ONNX model — it downloads
/// on first run into the app documents dir (see `KokoroAssetStore`
/// in `chat_voices_kokoro.dart`); until it lands, the manager runs
/// on the system engine and says so. The voices file IS bundled
/// (`assets/voices.json`, the two harness voices only).
///
/// Voice picks (evidence in docs/voices.md): the canonical Kokoro
/// voice table (hexgrad/Kokoro-82M VOICES.md) grades voices but
/// carries NO personality metadata — no Kokoro voice is documented
/// as warm, Southern, or steady. The picks are by documented
/// overall grade + training duration, and the warm/steady feel is
/// tuned with playback speed, not a voice trait. `af_heart` is the
/// only grade-A voice in the whole table (female). `am_michael` is
/// one of three American male voices tied at the best male grade
/// (B, C+ overall, H hours training); `am_fenrir` / `am_puck` are
/// the same-grade alternates — swap one id to try them.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'voice_alert_service.dart';

/// One selectable harness voice.
class ChatVoiceProfile {
  const ChatVoiceProfile({
    required this.id,
    required this.label,
    required this.kokoroVoiceId,
    required this.description,
    required this.isFemale,
    this.kokoroSpeed = 0.85,
    this.supertonicSid = 5,
    this.supertonicVoiceName = 'M1',
    this.supertonicSpeed = 0.92,
  });

  /// Stable id persisted in SharedPreferences.
  final String id;

  /// Picker label.
  final String label;

  /// Kokoro voice id (e.g. `am_michael`); the system-TTS engine
  /// ignores it and uses pitch/rate instead.
  final String kokoroVoiceId;

  /// One-line description shown under the picker label.
  final String description;

  final bool isFemale;

  /// Kokoro synthesis speed. 1.0 is Kokoro's natural rate, which
  /// Jeremy reported live (2026-12-11) as way too fast; 0.85 is
  /// the steady pace. Kokoro accepts 0.5–2.0.
  final double kokoroSpeed;

  /// Supertonic 3 speaker id (voice.bin order: sid 0-4 = F1-F5,
  /// 5-9 = M1-M5) and its display name.
  final int supertonicSid;
  final String supertonicVoiceName;

  /// Supertonic synthesis speed. 1.0 is its natural rate; 0.92
  /// is the steady Roscoe-style pace without the drag that made
  /// slowed Kokoro sound robotic.
  final double supertonicSpeed;

  /// Voice name for [engineName], for the header label.
  String voiceNameFor(String engineName) => switch (engineName) {
        'Supertonic' => supertonicVoiceName,
        'Kokoro' => kokoroVoiceId,
        _ => 'system voice',
      };
}

/// Roscoe-style default: American male, mid-pitched, warm, steady.
///
/// Pick: `am_michael` — Overall Grade B, Target Quality B, H hours
/// (1–10 h) training in the canonical Kokoro-82M VOICES.md table,
/// tied for the best grade of any American male voice (with
/// `am_fenrir` and `am_puck`, same grade — no documented
/// differentiator between the three, so the feel is tuned by
/// voice pick, and the alternates are one id swap away). No Kokoro
/// voice is documented as Southern; this is the closest documented
/// match to "decent, not robotic, warm, steady" — the highest-graded
/// American male voice, played at the steady 0.85 pace.
const ChatVoiceProfile roscoeVoiceProfile = ChatVoiceProfile(
  id: 'roscoe',
  label: 'Roscoe',
  kokoroVoiceId: 'am_michael',
  description: 'American male · warm, steady · default',
  isFemale: false,
  kokoroSpeed: 0.85,
  supertonicSid: 5,
  supertonicVoiceName: 'M1',
  supertonicSpeed: 0.92,
);

/// Female version with the same feel.
///
/// Pick: `af_heart` — the ONLY grade-A voice in the whole Kokoro
/// table (Overall Grade A, ❤️ trait, HH hours training), the
/// flagship Kokoro voice. Same steady 0.85 pace as the male pick.
const ChatVoiceProfile roscoeFemaleVoiceProfile = ChatVoiceProfile(
  id: 'roscoe-female',
  label: 'Roscoe (female)',
  kokoroVoiceId: 'af_heart',
  description: 'American female · warm, steady · same feel',
  isFemale: true,
  kokoroSpeed: 0.85,
  supertonicSid: 0,
  supertonicVoiceName: 'F1',
  supertonicSpeed: 0.92,
);

/// The two profiles, in picker order. Exactly two — the male
/// default and the female version Jeremy asked for.
const List<ChatVoiceProfile> chatVoiceProfiles = [
  roscoeVoiceProfile,
  roscoeFemaleVoiceProfile,
];

/// Thrown when speech was deliberately stopped (barge-in,
/// hang-up, mute). This is NOT an engine failure: the manager
/// must not fall back to another voice and ChatSpeech must not
/// retry — the operator interrupted on purpose.
class VoiceStoppedException implements Exception {
  const VoiceStoppedException();
  @override
  String toString() => 'VoiceStoppedException';
}

/// A TTS engine that can speak one profile. Both engines implement
/// this; the manager picks between them.
abstract class ChatVoiceEngine {
  /// True while a background model download is in flight.
  bool get provisioning => false;

  /// True when background provisioning failed (not retrying
  /// until next app start).
  bool get provisionFailed => false;

  /// Human-readable engine name for the operator ("Kokoro",
  /// "System TTS").
  String get engineName;

  /// True when this engine can speak right now (Kokoro: model
  /// assets present and initialized; system TTS: always true
  /// unless the platform channel fails).
  Future<bool> get available;

  /// Speak [text] in [profile]'s voice. Throws on failure so the
  /// caller can fall back or retry; never swallows an error into
  /// silence.
  Future<void> speak(String text, ChatVoiceProfile profile);

  /// Stop any utterance in progress. Never throws.
  Future<void> stop();
}

/// System-TTS engine: the OS voices behind `flutter_tts`.
///
/// Honest limit: this CANNOT reproduce a Roscoe-style voice — it
/// speaks with whatever voices the OS ships. It is the fallback
/// that keeps the harness talking when the Kokoro model is not
/// installed. Pace matches the Kokoro profiles (~0.85x); the
/// female profile gets a slightly higher pitch through the
/// synthesizer's rate only — `VoiceSynthesizer` exposes no pitch
/// control, so no pitch is faked here.
class SystemTtsVoiceEngine implements ChatVoiceEngine {
  SystemTtsVoiceEngine({VoiceSynthesizer? synthesizer})
      : _synthesizer = synthesizer ?? FlutterTtsVoiceSynthesizer();

  final VoiceSynthesizer _synthesizer;
  int _generation = 0;

  @override
  bool get provisioning => false;
  @override
  bool get provisionFailed => false;

  @override
  String get engineName => 'System TTS';

  @override
  Future<bool> get available async => true;

  @override
  Future<void> speak(String text, ChatVoiceProfile profile) async {
    // flutter_tts rate scale: 0.5 is normal pace (Windows maps it
    // to SpeakingRate = rate + 0.5, so 1.0 speaks at 1.5x — the
    // "way too quickly" Jeremy reported 2026-12-11). 0.35 lands
    // at ~0.85x, matching the Kokoro profiles' steady pace. The
    // profile's Kokoro voice id has no meaning to the OS engine.
    final gen = _generation;
    await _synthesizer.setSpeechRate(0.35);
    if (gen != _generation) throw const VoiceStoppedException();
    await _synthesizer.speak(text);
    if (gen != _generation) throw const VoiceStoppedException();
  }

  @override
  Future<void> stop() async {
    _generation++;
    try {
      await _synthesizer.stop();
    } catch (_) {}
  }
}

/// The persisted voice picker: which of [chatVoiceProfiles] the
/// operator chose. Stored as the profile id under
/// [prefsKey]; an unknown or missing stored id falls back to the
/// default — a stale id never leaves the harness voiceless.
class ChatVoicePicker {
  ChatVoicePicker({SharedPreferences? prefs}) : _prefs = prefs;

  static const String prefsKey = 'chat_voice_profile_id';

  final SharedPreferences? _prefs;

  ChatVoiceProfile _selected = roscoeVoiceProfile;

  ChatVoiceProfile get selected => _selected;

  /// Load the persisted selection (or the default). Pass the
  /// instance's prefs when constructed with one; otherwise reads
  /// `SharedPreferences.getInstance()`.
  Future<void> load() async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    final stored = prefs.getString(prefsKey);
    _selected = chatVoiceProfiles.firstWhere(
      (p) => p.id == stored,
      orElse: () => roscoeVoiceProfile,
    );
  }

  /// Select [profile] and persist it.
  Future<void> select(ChatVoiceProfile profile) async {
    _selected = profile;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setString(prefsKey, profile.id);
  }

  /// Select by id; unknown ids are ignored (selection unchanged).
  Future<bool> selectById(String id) async {
    final match = chatVoiceProfiles.where((p) => p.id == id).toList();
    if (match.isEmpty) return false;
    await select(match.first);
    return true;
  }
}

/// Owns the picker + the engine-selection rule and speaks through
/// whichever engine is live. The chat page builds one of these and
/// hands it to [ChatVoiceSynthesizer]; spoken replies then follow
/// the selected profile with no further wiring.
///
/// Fallback inside one speak: Kokoro is tried first when present;
/// on failure the system engine speaks the same text instead, and
/// [lastEngineName] records which engine actually spoke. Only when
/// BOTH fail does [speak] throw (so `ChatSpeech` can retry once).
/// The operator always knows which engine is speaking — see
/// [engineLabel].
class ChatVoiceManager {
  ChatVoiceManager({
    ChatVoicePicker? picker,
    ChatVoiceEngine? supertonicEngine,
    ChatVoiceEngine? kokoroEngine,
    ChatVoiceEngine? systemEngine,
  })  : _picker = picker ?? ChatVoicePicker(),
        _supertonicEngine = supertonicEngine,
        _kokoroEngine = kokoroEngine,
        _systemEngine = systemEngine ?? SystemTtsVoiceEngine();

  final ChatVoicePicker _picker;
  final ChatVoiceEngine? _supertonicEngine;
  final ChatVoiceEngine? _kokoroEngine;
  final ChatVoiceEngine _systemEngine;

  int _generation = 0;
  bool _initialized = false;
  bool _supertonicAvailable = false;
  bool _kokoroAvailable = false;
  Future<void>? _refreshInFlight;

  /// Name of the engine that spoke the last utterance, or the
  /// engine that will speak next when nothing has spoken yet.
  String _lastEngineName = 'System TTS';

  ChatVoiceProfile get selectedProfile => _picker.selected;

  List<ChatVoiceProfile> get profiles => chatVoiceProfiles;

  /// True once [init] has probed the engines.
  bool get isInitialized => _initialized;

  /// True when the Supertonic engine is present and initialized.
  bool get supertonicAvailable => _supertonicAvailable;

  /// True when the Kokoro engine is present and initialized.
  bool get kokoroAvailable => _kokoroAvailable;

  /// Supertonic background-download state, for an honest header.
  bool get supertonicProvisioning =>
      _supertonicEngine?.provisioning ?? false;
  bool get supertonicProvisionFailed =>
      _supertonicEngine?.provisionFailed ?? false;

  /// Engine that will speak next: Supertonic first (the better
  /// voice Jeremy asked for Dec 11, 2026 — Kokoro am_michael
  /// sounded robotic to him live), then Kokoro, then system TTS.
  String get nextEngineName => _supertonicAvailable
      ? 'Supertonic'
      : _kokoroAvailable
          ? 'Kokoro'
          : 'System TTS';

  /// Name of the engine that spoke last (or will speak next).
  String get lastEngineName => _lastEngineName;

  /// Why the last preferred-engine attempt fell back, when it
  /// did. Null when the preferred engine spoke last.
  String? _lastFallbackReason;

  String? get lastFallbackReason => _lastFallbackReason;

  /// Operator-facing label naming the engine that ACTUALLY spoke
  /// last (or will speak next before the first utterance), e.g.
  /// "Supertonic · M1" or "Kokoro (fallback) · am_michael".
  /// Shown in the chat header line — never claims an engine
  /// that did not produce the audio.
  String get engineLabel {
    final fallback = _lastFallbackReason != null &&
        _lastEngineName != nextEngineName;
    final engine =
        fallback ? '$_lastEngineName (fallback)' : _lastEngineName;
    return '$engine · ${_picker.selected.voiceNameFor(_lastEngineName)}';
  }

  /// Load the persisted profile and probe the engines.
  /// Never throws — a failed probe just means a fallback engine.
  Future<void> init() async {
    try {
      await _picker.load();
    } catch (e) {
      debugPrint('Chat voices: failed to load selection: $e');
    }
    await _probe();
    _lastEngineName = nextEngineName;
    _initialized = true;
  }

  Future<void> _probe() async {
    try {
      final supertonic = _supertonicEngine;
      _supertonicAvailable =
          supertonic != null && await supertonic.available;
    } catch (e) {
      debugPrint('Chat voices: Supertonic probe failed: $e');
      _supertonicAvailable = false;
    }
    try {
      final kokoro = _kokoroEngine;
      if (!_kokoroAvailable) {
        _kokoroAvailable = kokoro != null && await kokoro.available;
      }
    } catch (e) {
      debugPrint('Chat voices: Kokoro probe failed: $e');
      _kokoroAvailable = false;
    }
  }

  /// Re-probe engine availability (e.g. after a background model
  /// download lands). Cheap when everything is already up;
  /// concurrent calls share one probe. The page's status timer
  /// calls this so a freshly provisioned Supertonic model starts
  /// speaking without an app restart.
  Future<void> refresh() {
    return _refreshInFlight ??= _probe().whenComplete(() {
      _refreshInFlight = null;
      // Header must name the engine that will speak next once a
      // better model lands — not keep naming the old fallback.
      if (_lastFallbackReason == null) {
        _lastEngineName = nextEngineName;
      }
    });
  }

  /// Change the voice; persists, and stops any utterance in the
  /// old voice so the new one is heard next.
  Future<void> selectProfile(ChatVoiceProfile profile) async {
    await _picker.select(profile);
    await stop();
  }

  /// Speak [text] in the selected profile's voice. Supertonic
  /// first when available, Kokoro next, system TTS last. Text is
  /// made speakable first (see [speakableChatText]). Throws only
  /// when every engine fails.
  Future<void> speak(String text) async {
    final gen = _generation;
    final profile = _picker.selected;
    final spoken = speakableChatText(text);
    final chain = <ChatVoiceEngine>[
      if (_supertonicAvailable && _supertonicEngine != null)
        _supertonicEngine,
      if (_kokoroAvailable && _kokoroEngine != null) _kokoroEngine,
      _systemEngine,
    ];
    Object? lastError;
    for (var i = 0; i < chain.length; i++) {
      final engine = chain[i];
      try {
        await engine.speak(spoken, profile);
        if (gen != _generation) throw const VoiceStoppedException();
        _lastEngineName = engine.engineName;
        _lastFallbackReason = i == 0 ? null : '$lastError';
        return;
      } on VoiceStoppedException {
        // Deliberate interruption: never resurrect the utterance
        // in a fallback voice.
        rethrow;
      } catch (e) {
        if (gen != _generation) throw const VoiceStoppedException();
        lastError = e;
        debugPrint(
            'Chat voices: ${engine.engineName} speak failed: $e');
      }
    }
    throw StateError('All voice engines failed: $lastError');
  }

  /// Stop any utterance in progress on all engines. Bumps the
  /// generation so a reply still synthesizing is discarded
  /// instead of playing after the interruption.
  Future<void> stop() async {
    _generation++;
    await _supertonicEngine?.stop();
    await _kokoroEngine?.stop();
    await _systemEngine.stop();
  }
}

/// `VoiceSynthesizer` adapter around a [ChatVoiceManager] so
/// `ChatSpeech` — which speaks through a `VoiceSynthesizer` —
/// speaks in the selected voice with no change to `ChatSpeech`
/// itself. The manager's throw-on-both-engines-failed keeps
/// `ChatSpeech`'s one-retry behavior working.
class ChatVoiceSynthesizer implements VoiceSynthesizer {
  ChatVoiceSynthesizer(this.manager);

  final ChatVoiceManager manager;

  @override
  Future<void> speak(String text) => manager.speak(text);

  @override
  Future<void> stop() => manager.stop();

  @override
  Future<void> setSpeechRate(double rate) async {
    // Speech rate is owned by the voice profile (Kokoro speed /
    // system-TTS steady pace), not by the ChatSpeech caller.
  }
}


/// Make a chat reply speakable: strip list bullets and markup,
/// turn line breaks into sentence pauses, and cap very long
/// replies (status dumps) to the first sentences plus a pointer
/// to the screen. Reading a raw status dump aloud is half of
/// what made the voice sound robotic (Dec 11, 2026).
String speakableChatText(String text) {
  var t = text
      .replaceAll(RegExp(r'^\s*[•\-*]\s+', multiLine: true), '')
      .replaceAll('·', ',')
      .replaceAll(RegExp(r'\s*\n\s*'), '. ')
      .replaceAll(RegExp(r'\.{2,}'), '.')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  const cap = 420;
  if (t.length > cap) {
    final cut = t.lastIndexOf('. ', cap);
    t = cut > 120
        ? '${t.substring(0, cut + 1)} The rest is on screen.'
        : '${t.substring(0, cap)}… The rest is on screen.';
  }
  return t;
}

/// Split speakable text into sentence chunks for synthesis.
/// One long synthesis flattens prosody; sentence chunks with
/// short silences between them sound like a person pausing.
/// Pure and unit-testable.
List<String> chatSpeechChunks(String text) {
  final t = text.trim();
  if (t.isEmpty) return const [];
  // Protect decimal points ("3.5 dB" must not split into "3." /
  // "5 dB" — spoken numbers must match screen numbers).
  const dot = '\u0001';
  final protected = t.replaceAllMapped(
    RegExp(r'(\d)\.(\d)'),
    (m) => '${m[1]}$dot${m[2]}',
  );
  final parts = <String>[];
  final re = RegExp(r'[^.!?]+[.!?]+["”)]?|[^.!?]+$');
  for (final m in re.allMatches(protected)) {
    final part = m.group(0)!.trim().replaceAll(dot, '.');
    if (part.isNotEmpty) parts.add(part);
  }
  return parts.isEmpty ? [t] : parts;
}

/// Encode 16-bit mono PCM samples as a WAV file (44-byte RIFF
/// header + samples). Shared by the Kokoro engine — which writes
/// its synthesized audio to a temp file for playback — and kept
/// here, package-free, so the encoding is unit-testable without
/// the Kokoro model or any audio plugin.
Uint8List kokoroWavBytes(Int16List pcm, int sampleRate) {
  final dataSize = pcm.length * 2;
  final out = BytesBuilder();
  void tag(String s) => out.add(s.codeUnits);
  void u32(int v) {
    final b = ByteData(4)..setUint32(0, v, Endian.little);
    out.add(b.buffer.asUint8List());
  }

  void u16(int v) {
    final b = ByteData(2)..setUint16(0, v, Endian.little);
    out.add(b.buffer.asUint8List());
  }

  tag('RIFF');
  u32(36 + dataSize);
  tag('WAVE');
  tag('fmt ');
  u32(16); // PCM subchunk size
  u16(1); // audio format: PCM
  u16(1); // channels: mono
  u32(sampleRate);
  u32(sampleRate * 2); // byte rate
  u16(2); // block align
  u16(16); // bits per sample
  tag('data');
  u32(dataSize);
  final pcmBytes = Uint8List.view(pcm.buffer, pcm.offsetInBytes, dataSize);
  out.add(pcmBytes);
  return out.takeBytes();
}
