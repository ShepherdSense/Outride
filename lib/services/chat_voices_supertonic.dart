/// Supertonic 3 voice engine for the chat harness — on-device
/// neural TTS via sherpa-onnx (already in the tree for Whisper).
///
/// Why: Jeremy live-tested Kokoro `am_michael` Dec 11, 2026 and
/// called it robotic. Supertonic 3 (Supertone, 99M params, int8
/// sherpa-onnx bundle, 44.1 kHz, ten voice styles M1-M5/F1-F5)
/// is the best practical local step up that runs on Windows CPU
/// inside this Flutter app: ~123 MB download, faster than real
/// time on desktop CPU, no GPU, no cloud. Piper would be a step
/// DOWN in naturalness; Chatterbox/F5/Orpheus need a GPU-class
/// runtime this app does not carry. Honest limit: it is still a
/// local model — closer to a person than Kokoro, not a person,
/// and not Roscoe's actual voice (that is cloud-side and cannot
/// be copied into the app).
///
/// Model files live in `<documents>/supertonic/` (flat). They
/// download once from the sherpa-onnx `tts-models` GitHub
/// release (tarball SHA-256 pinned below) or are pre-staged
/// there; exact-size checks gate trust, same pattern as Whisper.
/// Until the model lands, [available] is false and the manager
/// speaks through Kokoro, then system TTS — never silence, and
/// the header always names the engine that actually spoke.
///
/// Synthesis runs in a background isolate (FFI is synchronous),
/// sentence-chunked with short silences between chunks so
/// prosody pauses like a person. Playback is media_kit, same as
/// the Kokoro engine. [stop] cuts playback immediately — that is
/// what makes voice-call barge-in work.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'chat_voices.dart';

/// The seven files Supertonic 3 (int8) needs, by exact name.
const List<String> supertonicModelFileNames = [
  'duration_predictor.int8.onnx',
  'text_encoder.int8.onnx',
  'vector_estimator.int8.onnx',
  'vocoder.int8.onnx',
  'tts.json',
  'unicode_indexer.bin',
  'voice.bin',
];

/// Exact sizes (bytes) in the pinned `tts-models` release
/// tarball, measured Dec 11, 2026 from
/// sherpa-onnx-supertonic-3-tts-int8-2026-05-11.tar.bz2
/// (128,774,318 bytes, sha256
/// 82fa96f91c4ef8abaae3a14a3f4153facf88bed821d1f7331cec2700f432c427).
/// Presence requires an exact size match.
const Map<String, int> supertonicModelExpectedBytes = {
  'duration_predictor.int8.onnx': 3700147,
  'text_encoder.int8.onnx': 36416150,
  'vector_estimator.int8.onnx': 78400833,
  'vocoder.int8.onnx': 25991073,
  'tts.json': 8253,
  'unicode_indexer.bin': 262144,
  'voice.bin': 517168,
};

/// One-time model download (sherpa-onnx `tts-models` release).
const String supertonicModelTarballUrl =
    'https://github.com/k2-fsa/sherpa-onnx/releases/download/'
    'tts-models/sherpa-onnx-supertonic-3-tts-int8-2026-05-11.tar.bz2';

const int supertonicTarballBytes = 128774318;
const String supertonicTarballSha256 =
    '82fa96f91c4ef8abaae3a14a3f4153facf88bed821d1f7331cec2700f432c427';

/// True when all seven model files exist in [dir] at exact sizes.
bool supertonicModelFilesPresent(
  Directory dir, {
  Map<String, int> expectedBytes = supertonicModelExpectedBytes,
}) {
  for (final name in supertonicModelFileNames) {
    final file = File('${dir.path}/$name');
    try {
      if (!file.existsSync()) return false;
      if (file.lengthSync() != (expectedBytes[name] ?? -1)) {
        return false;
      }
    } catch (_) {
      return false;
    }
  }
  return true;
}

/// Extract the seven model files from a `.tar.bz2` into
/// [destDirPath]. Top-level and synchronous for [compute];
/// `.part` + rename so a killed extract never leaves a
/// half-written model under its real name. (Same pattern as
/// Whisper provisioning in chat_voice_input_whisper.dart.)
bool extractSupertonicModelFiles(
  (String, String) paths, {
  Map<String, int> expectedBytes = supertonicModelExpectedBytes,
}) {
  final (tarballPath, destDirPath) = paths;
  final destDir = Directory(destDirPath);
  final tarPath = '$destDirPath/.supertonic-model.tar';
  try {
    destDir.createSync(recursive: true);
    final tarOut = OutputFileStream(tarPath);
    try {
      BZip2Decoder().decodeStream(InputFileStream(tarballPath), tarOut);
    } finally {
      tarOut.closeSync();
    }
    final wanted = supertonicModelFileNames.toSet();
    final found = <String>{};
    TarDecoder().decodeStream(
      InputFileStream(tarPath),
      verify: true,
      keepEntries: false,
      callback: (entry) {
        final base = entry.name.split('/').last;
        if (!entry.isFile || !wanted.contains(base)) return;
        File('$destDirPath/$base.part')
            .writeAsBytesSync(entry.content, flush: true);
        found.add(base);
      },
    );
    if (found.length != wanted.length) return false;
    // Validate every part BEFORE renaming any, so a bad set
    // never leaves a mixed-version model that passes sizes.
    for (final name in supertonicModelFileNames) {
      final part = File('$destDirPath/$name.part');
      if (part.lengthSync() != (expectedBytes[name] ?? -1)) {
        return false;
      }
    }
    for (final name in supertonicModelFileNames) {
      File('$destDirPath/$name.part').renameSync('$destDirPath/$name');
    }
    return supertonicModelFilesPresent(destDir,
        expectedBytes: expectedBytes);
  } catch (_) {
    return false;
  } finally {
    for (final name in supertonicModelFileNames) {
      final part = File('$destDirPath/$name.part');
      if (part.existsSync()) {
        try {
          part.deleteSync();
        } catch (_) {}
      }
    }
    final tar = File(tarPath);
    if (tar.existsSync()) {
      try {
        tar.deleteSync();
      } catch (_) {}
    }
  }
}

/// Synthesizer seam: (chunks, modelDir, sid, speed) -> WAV bytes.
/// The default runs sherpa-onnx in a background isolate.
typedef SupertonicSynthesizer = Future<Uint8List> Function(
  List<String> chunks,
  Directory modelDir,
  int sid,
  double speed,
);

/// Model provisioning seam for tests.
typedef SupertonicModelProvisioner = Future<bool> Function(Directory dir);

Future<Uint8List> _synthesizeWithSherpa(
  List<String> chunks,
  Directory modelDir,
  int sid,
  double speed,
) {
  final dirPath = modelDir.path;
  return Isolate.run(() {
    sherpa.initBindings();
    final tts = sherpa.OfflineTts(
      sherpa.OfflineTtsConfig(
        model: sherpa.OfflineTtsModelConfig(
          supertonic: sherpa.OfflineTtsSupertonicModelConfig(
            durationPredictor: '$dirPath/duration_predictor.int8.onnx',
            textEncoder: '$dirPath/text_encoder.int8.onnx',
            vectorEstimator: '$dirPath/vector_estimator.int8.onnx',
            vocoder: '$dirPath/vocoder.int8.onnx',
            ttsJson: '$dirPath/tts.json',
            unicodeIndexer: '$dirPath/unicode_indexer.bin',
            voiceStyle: '$dirPath/voice.bin',
          ),
          numThreads: 4,
          debug: false,
        ),
        maxNumSentences: 1,
      ),
    );
    try {
      final pcm = <int>[];
      var sampleRate = 44100;
      for (var i = 0; i < chunks.length; i++) {
        final audio = tts.generateWithConfig(
          text: chunks[i],
          config: sherpa.OfflineTtsGenerationConfig(
            sid: sid,
            speed: speed,
            // Quality floor: below 5 steps Supertonic picks up
            // metallic artifacts and flattened prosody.
            numSteps: 5,
            extra: const {'lang': 'en'},
          ),
        );
        if (audio.samples.isEmpty) continue;
        sampleRate = audio.sampleRate;
        for (final v in audio.samples) {
          pcm.add((v.clamp(-1.0, 1.0) * 32767).round());
        }
        // Natural pause between sentences (~220 ms).
        if (i < chunks.length - 1) {
          pcm.addAll(List.filled((sampleRate * 0.22).round(), 0));
        }
      }
      if (pcm.isEmpty) {
        throw StateError('Supertonic returned empty audio');
      }
      return kokoroWavBytes(Int16List.fromList(pcm), sampleRate);
    } finally {
      tts.free();
    }
  });
}

Future<bool> _downloadAndExtractModel(Directory dir) async {
  final tarball = File('${dir.path}/.supertonic-model.tar.bz2');
  final part = File('${tarball.path}.part');
  final client = http.Client();
  try {
    await dir.create(recursive: true);
    final response = await client
        .send(http.Request('GET', Uri.parse(supertonicModelTarballUrl)))
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      debugPrint(
          'Chat voice (Supertonic): download HTTP ${response.statusCode}');
      return false;
    }
    final sink = part.openWrite();
    var written = 0;
    try {
      await for (final chunk
          in response.stream.timeout(const Duration(seconds: 60))) {
        written += chunk.length;
        // Hard cap while streaming: a broken/hostile server must
        // not fill the disk before the size check runs.
        if (written > supertonicTarballBytes) {
          throw StateError('Supertonic download exceeded expected size');
        }
        sink.add(chunk);
      }
    } finally {
      await sink.close();
    }
    if (written != supertonicTarballBytes) {
      debugPrint(
          'Chat voice (Supertonic): download truncated ($written bytes)');
      return false;
    }
    final digest = await sha256.bind(part.openRead()).first;
    if (digest.toString() != supertonicTarballSha256) {
      debugPrint('Chat voice (Supertonic): SHA-256 mismatch, rejecting');
      return false;
    }
    await part.rename(tarball.path);
    final ok = await compute(
      extractSupertonicModelFiles,
      (tarball.path, dir.path),
    );
    return ok && supertonicModelFilesPresent(dir);
  } catch (e) {
    debugPrint('Chat voice (Supertonic): provisioning failed: $e');
    return false;
  } finally {
    client.close();
    for (final file in [part, tarball]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }
}

/// Supertonic implementation of [ChatVoiceEngine].
///
/// [available] never blocks on the ~123 MB download: when the
/// model is missing it kicks provisioning off in the background
/// and reports false, so Kokoro speaks meanwhile. The manager's
/// refresh (page status timer) picks Supertonic up when it lands.
class SupertonicVoiceEngine implements ChatVoiceEngine {
  SupertonicVoiceEngine({
    Directory? modelDir,
    SupertonicSynthesizer? synthesizer,
    SupertonicModelProvisioner? provisioner,
    Player Function()? playerFactory,
  })  : _injectedModelDir = modelDir,
        _synthesizer = synthesizer ?? _synthesizeWithSherpa,
        _provisioner = provisioner ?? _downloadAndExtractModel,
        _playerFactory = playerFactory ?? Player.new;

  final Directory? _injectedModelDir;
  final SupertonicSynthesizer _synthesizer;
  final SupertonicModelProvisioner _provisioner;
  final Player Function() _playerFactory;

  Directory? _modelDir;
  Player? _player;
  int _generation = 0;

  // Provisioning is shared across engine instances (tab switches
  // build a new engine): one download per model dir, ever, so
  // two engines never write the same .part/tarball paths.
  static final Map<String, Future<bool>> _sharedProvision = {};
  static final Set<String> _sharedProvisionFailed = {};

  @override
  bool get provisioning =>
      _modelDir != null && _sharedProvision.containsKey(_modelDir!.path);
  @override
  bool get provisionFailed =>
      _modelDir != null &&
      _sharedProvisionFailed.contains(_modelDir!.path);

  @override
  String get engineName => 'Supertonic';

  Future<Directory> _resolveModelDir() async {
    if (_modelDir != null) return _modelDir!;
    if (_injectedModelDir != null) {
      return _modelDir = _injectedModelDir;
    }
    final docs = await getApplicationDocumentsDirectory();
    return _modelDir = Directory('${docs.path}/supertonic');
  }

  @override
  Future<bool> get available async {
    try {
      final dir = await _resolveModelDir();
      if (supertonicModelFilesPresent(dir)) return true;
      // Missing: provision in the background once. A failed
      // attempt is not retried every probe (the page probes on
      // a timer) — it retries on next app start.
      if (!_sharedProvisionFailed.contains(dir.path) &&
          !_sharedProvision.containsKey(dir.path)) {
        debugPrint(
            'Chat voice (Supertonic): provisioning model into ${dir.path}');
        final flight = _provisioner(dir).then((ok) {
          if (!ok) _sharedProvisionFailed.add(dir.path);
          return ok;
        }).whenComplete(() => _sharedProvision.remove(dir.path));
        _sharedProvision[dir.path] = flight;
        unawaited(flight);
      }
      return false;
    } catch (e) {
      debugPrint('Chat voice (Supertonic): probe failed: $e');
      return false;
    }
  }

  @override
  Future<void> speak(String text, ChatVoiceProfile profile) async {
    final gen = _generation;
    final dir = await _resolveModelDir();
    if (!supertonicModelFilesPresent(dir)) {
      throw StateError('Supertonic model not installed');
    }
    final chunks = chatSpeechChunks(text);
    if (chunks.isEmpty) throw StateError('Nothing to speak');
    final wav = await _synthesizer(
      chunks,
      dir,
      profile.supertonicSid,
      profile.supertonicSpeed,
    ).timeout(const Duration(seconds: 60));
    // Barged in / hung up while synthesizing: discard, never play.
    if (gen != _generation) throw const VoiceStoppedException();
    final tmp = await getTemporaryDirectory();
    final file = File(
        '${tmp.path}/chat_voice_supertonic_${DateTime.now().microsecondsSinceEpoch}_$gen.wav');
    await file.writeAsBytes(wav);
    if (gen != _generation) {
      try { await file.delete(); } catch (_) {}
      throw const VoiceStoppedException();
    }
    final player = _player ??= _playerFactory();
    await player.open(Media('file://${file.path}'), play: true);
    // Duration from WAV size: 44-byte header, 16-bit mono.
    final seconds = (wav.length - 44) / 2 / 44100;
    try {
      await player.stream.completed
          .firstWhere((done) => done)
          .timeout(Duration(seconds: seconds.ceil() + 15));
    } on TimeoutException {
      debugPrint('Supertonic voice: playback timed out; continuing');
    } finally {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  @override
  Future<void> stop() async {
    _generation++;
    try {
      await _player?.stop();
    } catch (_) {}
  }
}
