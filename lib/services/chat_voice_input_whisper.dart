/// Whisper voice input for the chat harness (Windows).
///
/// Why: live testing Dec 11, 2026 showed the legacy Windows path
/// (`speech_to_text_windows` -> SAPI 5 `LoadDictation`, Microsoft
/// Speech Recognizer 8.0) hears the mic but swaps words — untrained
/// dictation quality, not a permission/device problem. This
/// implementation records 16 kHz mono PCM with the `record` package
/// (MediaFoundation on Windows) and transcribes on-device with
/// Whisper tiny.en (int8) via sherpa-onnx. No audio leaves the
/// machine; the only network use is the one-time model download.
///
/// Model files live in `<documents>/whisper/`:
///   tiny.en-encoder.int8.onnx  (~12.9 MB)
///   tiny.en-decoder.int8.onnx  (~89.9 MB)
///   tiny.en-tokens.txt         (~0.8 MB)
/// Pre-provisioned files in that directory are used as-is. When they
/// are missing, [WhisperVoiceInput.initialize] downloads
/// `sherpa-onnx-whisper-tiny.en.tar.bz2` (~118 MB) from the
/// sherpa-onnx `asr-models` GitHub release and extracts just those
/// three files. Any failure deletes partials and reports
/// unavailable — it never fakes a transcript.
///
/// Contract notes (same [ChatVoiceInput] seam as the SAPI path):
/// tap to start, tap again (or the listen timeout) to stop and
/// transcribe. There are no partial results — Whisper here is
/// offline, so [ChatVoiceInput.startListening]'s callback fires
/// exactly once, with `finalResult == true`, after transcription.
/// Silence, a too-short clip, or any failure delivers `('', true)`
/// so the screen resets instead of hanging.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'chat_voice_input.dart';

/// The three files Whisper tiny.en (int8) needs, by exact name.
const List<String> whisperModelFileNames = [
  'tiny.en-encoder.int8.onnx',
  'tiny.en-decoder.int8.onnx',
  'tiny.en-tokens.txt',
];

/// Exact sizes (bytes) of the model files in the pinned
/// `asr-models` release tarball (118,071,777 bytes), verified
/// against the extracted files Dec 11, 2026:
///   tiny.en-encoder.int8.onnx  12,937,772 B
///     sha256 0ce578b827c94a961aacb8fa14b02f096504b337e5c94be37c36238cbe3e8bc6
///   tiny.en-decoder.int8.onnx  89,853,865 B
///     sha256 06c0e6ff6348d427e51839219d1c886c18cfdf411e629e33f5e1679bff9c1527
///   tiny.en-tokens.txt            835,554 B
///     sha256 306cd27f03c1a714eca7108e03d66b7dc042abe8c258b44c199a7ed9838dd930
/// Presence requires an exact size match, so a truncated or
/// placeholder file is rejected and re-provisioned.
const Map<String, int> whisperModelExpectedBytes = {
  'tiny.en-encoder.int8.onnx': 12937772,
  'tiny.en-decoder.int8.onnx': 89853865,
  'tiny.en-tokens.txt': 835554,
};

/// One-time model download (sherpa-onnx `asr-models` release).
const String whisperModelTarballUrl =
    'https://github.com/k2-fsa/sherpa-onnx/releases/download/'
    'asr-models/sherpa-onnx-whisper-tiny.en.tar.bz2';

/// Sample rate Whisper expects; the recorder is configured to match.
const int whisperSampleRate = 16000;

/// True when all three model files exist in [dir] at their exact
/// expected sizes. Synchronous on purpose: cheap stat calls, safe to use as
/// a presence probe.
bool whisperModelFilesPresent(
  Directory dir, {
  Map<String, int> expectedBytes = whisperModelExpectedBytes,
}) {
  for (final name in whisperModelFileNames) {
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

/// Parse a WAV file's PCM samples into mono Float32 in [-1, 1].
///
/// Handles RIFF chunk walking (fmt/data in any order, extra chunks
/// skipped), 16-bit integer PCM (what `record` writes for
/// [AudioEncoder.wav]) and 32-bit float PCM, and downmixes
/// multi-channel audio by averaging. Returns null when the bytes
/// are not a supported WAV or the sample rate does not match
/// [expectedSampleRate] (Whisper would transcribe garbage).
Float32List? wavToFloat32Mono(
  Uint8List bytes, {
  int expectedSampleRate = whisperSampleRate,
}) {
  if (bytes.length < 44) return null;
  final data = ByteData.sublistView(bytes);
  String tag(int offset) => String.fromCharCodes(bytes, offset, offset + 4);
  if (tag(0) != 'RIFF' || tag(8) != 'WAVE') return null;

  int? audioFormat;
  int? channels;
  int? sampleRate;
  int? bitsPerSample;
  int? dataOffset;
  int? dataLength;

  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final chunkId = tag(offset);
    final chunkSize = data.getUint32(offset + 4, Endian.little);
    final chunkStart = offset + 8;
    if (chunkId == 'fmt ' && chunkSize >= 16) {
      audioFormat = data.getUint16(chunkStart, Endian.little);
      channels = data.getUint16(chunkStart + 2, Endian.little);
      sampleRate = data.getUint32(chunkStart + 4, Endian.little);
      bitsPerSample = data.getUint16(chunkStart + 14, Endian.little);
      // WAVE_FORMAT_EXTENSIBLE: real format is the first two bytes
      // of the SubFormat GUID at offset 24.
      if (audioFormat == 0xFFFE && chunkSize >= 40) {
        audioFormat = data.getUint16(chunkStart + 24, Endian.little);
      }
    } else if (chunkId == 'data') {
      dataOffset = chunkStart;
      dataLength = chunkSize;
      break;
    }
    // Chunks are word-aligned.
    offset = chunkStart + chunkSize + (chunkSize.isOdd ? 1 : 0);
  }

  if (audioFormat == null ||
      channels == null ||
      channels < 1 ||
      sampleRate != expectedSampleRate ||
      dataOffset == null ||
      dataLength == null) {
    return null;
  }
  final bytesPerSample = (bitsPerSample ?? 0) ~/ 8;
  if (bytesPerSample <= 0) return null;
  final frameSize = bytesPerSample * channels;
  final available = bytes.length - dataOffset;
  final usable = dataLength < available ? dataLength : available;
  final frames = usable ~/ frameSize;
  if (frames <= 0) return Float32List(0);

  final samples = Float32List(frames);
  for (var frame = 0; frame < frames; frame++) {
    var sum = 0.0;
    for (var channel = 0; channel < channels; channel++) {
      final pos = dataOffset + frame * frameSize + channel * bytesPerSample;
      if (audioFormat == 1 && bitsPerSample == 16) {
        sum += data.getInt16(pos, Endian.little) / 32768.0;
      } else if (audioFormat == 3 && bitsPerSample == 32) {
        sum += data.getFloat32(pos, Endian.little);
      } else {
        return null;
      }
    }
    samples[frame] = sum / channels;
  }
  return samples;
}

/// Extract the three Whisper model files from a `.tar.bz2` at
/// [tarballPath] into [destDirPath]. Top-level and synchronous so it
/// can run in a background isolate via [compute]; returns true only
/// when all three files landed at their exact expected sizes. Files are
/// written to `.part` names first and renamed, so a killed extract
/// never leaves a half-written model under its real name.
bool extractWhisperModelFiles(
  (String, String) paths, {
  Map<String, int> expectedBytes = whisperModelExpectedBytes,
}) {
  final (tarballPath, destDirPath) = paths;
  final destDir = Directory(destDirPath);
  final tarPath = '$destDirPath/.whisper-model.tar';
  try {
    destDir.createSync(recursive: true);
    // Stream bzip2 -> tar on disk instead of loading ~260 MB of
    // decompressed archive into RAM.
    final tarOut = OutputFileStream(tarPath);
    try {
      BZip2Decoder().decodeStream(InputFileStream(tarballPath), tarOut);
    } finally {
      tarOut.closeSync();
    }
    final wanted = whisperModelFileNames.toSet();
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
    for (final name in whisperModelFileNames) {
      final part = File('$destDirPath/$name.part');
      if (part.lengthSync() != (expectedBytes[name] ?? -1)) {
        return false;
      }
      part.renameSync('$destDirPath/$name');
    }
    return whisperModelFilesPresent(destDir, expectedBytes: expectedBytes);
  } catch (_) {
    return false;
  } finally {
    for (final name in whisperModelFileNames) {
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

/// Recorder seam so tests can substitute a fake microphone.
abstract class WhisperRecorder {
  Future<bool> hasPermission();
  Future<void> start(String path);
  Future<String?> stop();
}

class _RecordPackageRecorder implements WhisperRecorder {
  final AudioRecorder _recorder = AudioRecorder();

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<void> start(String path) {
    return _recorder.start(
      const RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: whisperSampleRate,
        numChannels: 1,
      ),
      path: path,
    );
  }

  @override
  Future<String?> stop() => _recorder.stop();
}

/// Transcriber seam: samples + model dir -> text. The default runs
/// sherpa-onnx in a background isolate.
typedef WhisperTranscriber = Future<String> Function(
  Float32List samples,
  Directory modelDir,
);

/// Model provisioning seam: make the model files present in [dir],
/// returning true on success. The default downloads + extracts.
typedef WhisperModelProvisioner = Future<bool> Function(Directory dir);

/// Shared Whisper transcription (tap-to-talk and voice-call
/// mode both use it).
Future<String> transcribeWhisperSamples(
  Float32List samples,
  Directory modelDir,
) {
  final dirPath = modelDir.path;
  return Isolate.run(() {
    // FFI bindings are per-isolate.
    sherpa.initBindings();
    final recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          whisper: sherpa.OfflineWhisperModelConfig(
            encoder: '$dirPath/tiny.en-encoder.int8.onnx',
            decoder: '$dirPath/tiny.en-decoder.int8.onnx',
            language: 'en',
            task: 'transcribe',
          ),
          tokens: '$dirPath/tiny.en-tokens.txt',
          modelType: 'whisper',
          numThreads: 2,
          debug: false,
        ),
      ),
    );
    try {
      final stream = recognizer.createStream();
      try {
        stream.acceptWaveform(
          samples: samples,
          sampleRate: whisperSampleRate,
        );
        recognizer.decode(stream);
        return recognizer.getResult(stream).text;
      } finally {
        stream.free();
      }
    } finally {
      recognizer.free();
    }
  });
}

Future<bool> _downloadAndExtractModel(Directory dir) async {
  final tarball = File('${dir.path}/.sherpa-onnx-whisper-tiny.en.tar.bz2');
  final part = File('${tarball.path}.part');
  final client = http.Client();
  try {
    await dir.create(recursive: true);
    final response = await client.send(
      http.Request('GET', Uri.parse(whisperModelTarballUrl)),
    );
    if (response.statusCode != 200) {
      debugPrint(
        'Chat voice (Whisper): model download HTTP ${response.statusCode}',
      );
      return false;
    }
    final sink = part.openWrite();
    var written = 0;
    try {
      await for (final chunk in response.stream) {
        written += chunk.length;
        sink.add(chunk);
      }
    } finally {
      await sink.close();
    }
    final expectedLength = response.contentLength ?? -1;
    if (expectedLength > 0 && written != expectedLength) {
      debugPrint(
        'Chat voice (Whisper): model download truncated '
        '($written of ${response.contentLength} bytes)',
      );
      return false;
    }
    await part.rename(tarball.path);
    final ok = await compute(
      extractWhisperModelFiles,
      (tarball.path, dir.path),
    );
    if (!ok) {
      debugPrint('Chat voice (Whisper): model extract failed');
    }
    return ok && whisperModelFilesPresent(dir);
  } catch (e) {
    debugPrint('Chat voice (Whisper): model provisioning failed: $e');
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

/// Whisper (sherpa-onnx) implementation of [ChatVoiceInput].
class WhisperVoiceInput implements ChatVoiceInput {
  WhisperVoiceInput({
    Directory? modelDir,
    WhisperRecorder? recorder,
    WhisperTranscriber? transcriber,
    WhisperModelProvisioner? provisioner,
  })  : _injectedModelDir = modelDir,
        _recorder = recorder ?? _RecordPackageRecorder(),
        _transcriber = transcriber ?? transcribeWhisperSamples,
        _provisioner = provisioner ?? _downloadAndExtractModel;

  final Directory? _injectedModelDir;
  final WhisperRecorder _recorder;
  final WhisperTranscriber _transcriber;
  final WhisperModelProvisioner _provisioner;

  Directory? _modelDir;
  Future<bool>? _initializeInFlight;
  Future<void>? _startInFlight;
  bool _available = false;
  bool _listening = false;
  bool _finishing = false;
  Timer? _timeoutTimer;
  String? _recordPath;
  void Function(String text, bool finalResult)? _onResult;

  @override
  bool get available => _available;

  @override
  bool get listening => _listening;

  Future<Directory> _resolveModelDir() async {
    if (_modelDir != null) return _modelDir!;
    if (_injectedModelDir != null) {
      return _modelDir = _injectedModelDir;
    }
    final docs = await getApplicationDocumentsDirectory();
    return _modelDir = Directory('${docs.path}/whisper');
  }

  @override
  Future<bool> initialize() {
    if (_available) return Future.value(true);
    // Concurrent callers (double mic tap during the first-use
    // model download) share one provisioning run instead of
    // racing downloads into the same .part files.
    return _initializeInFlight ??= _initializeInner().whenComplete(() {
      _initializeInFlight = null;
    });
  }

  Future<bool> _initializeInner() async {
    try {
      final dir = await _resolveModelDir();
      if (!whisperModelFilesPresent(dir)) {
        // First use on this machine: ~118 MB download + extract.
        // Pre-provisioned files skip this entirely.
        debugPrint(
          'Chat voice (Whisper): provisioning model into ${dir.path}',
        );
        if (!await _provisioner(dir) || !whisperModelFilesPresent(dir)) {
          _available = false;
          return false;
        }
      }
      // On Windows record_windows always reports true (mic privacy
      // is enforced by the OS at capture time and surfaces as a
      // start failure / empty file); elsewhere this is a real check.
      if (!await _recorder.hasPermission()) {
        debugPrint('Chat voice (Whisper): microphone permission denied');
        _available = false;
        return false;
      }
      _available = true;
    } catch (e) {
      debugPrint('Chat voice (Whisper): initialize failed: $e');
      _available = false;
    }
    return _available;
  }

  @override
  Future<void> startListening({
    required void Function(String text, bool finalResult) onResult,
    required double timeoutSecs,
  }) async {
    if (_listening) return;
    if (_finishing || !_available) {
      onResult('', true);
      return;
    }
    // Claim the listening state synchronously, before any await,
    // so a fast second tap (stop) or a second start cannot race
    // past the guard and record with the UI showing idle.
    _listening = true;
    _onResult = onResult;
    final startFuture = () async {
      final dir = await _resolveModelDir();
      final stamp = DateTime.now().microsecondsSinceEpoch;
      final path = '${dir.path}/.whisper-capture-$stamp.wav';
      _recordPath = path;
      await dir.create(recursive: true);
      await _recorder.start(path);
    }();
    _startInFlight = startFuture;
    try {
      await startFuture;
    } catch (e) {
      debugPrint('Chat voice (Whisper): record start failed: $e');
      _listening = false;
      _onResult = null;
      _recordPath = null;
      onResult('', true);
      return;
    }
    if (timeoutSecs > 0) {
      _timeoutTimer = Timer(
        Duration(milliseconds: (timeoutSecs * 1000).round()),
        () => unawaited(_finish()),
      );
    }
  }

  @override
  Future<void> stop() => _finish();

  /// Stop recording, transcribe, deliver exactly one final result.
  /// Idempotent: the screen calls [stop] again from its final-result
  /// handler, and the timeout can race a manual tap.
  Future<void> _finish() async {
    if (!_listening || _finishing) return;
    _finishing = true;
    _listening = false;
    // If stop raced the recorder start, let the start settle
    // before stopping so the native recorder is never left
    // running with the UI idle.
    try {
      await _startInFlight;
    } catch (_) {}
    _startInFlight = null;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    final onResult = _onResult;
    final recordPath = _recordPath;
    _onResult = null;
    _recordPath = null;

    var text = '';
    String? wavPath = recordPath;
    try {
      wavPath = await _recorder.stop().timeout(const Duration(seconds: 5),
              onTimeout: () => null) ??
          recordPath;
      if (wavPath != null) {
        final bytes = await File(wavPath).readAsBytes();
        final samples = wavToFloat32Mono(bytes);
        // Under ~0.25 s there is nothing to transcribe; Whisper on
        // near-silence tends to hallucinate, so deliver empty.
        if (samples != null && samples.length >= whisperSampleRate ~/ 4) {
          final dir = await _resolveModelDir();
          text = (await _transcriber(samples, dir)
                  .timeout(const Duration(seconds: 60)))
              .trim();
        }
      }
    } catch (e) {
      debugPrint('Chat voice (Whisper): transcription failed: $e');
      text = '';
    } finally {
      for (final path in {wavPath, recordPath}) {
        if (path == null) continue;
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
      _finishing = false;
    }
    onResult?.call(text, true);
  }
}
