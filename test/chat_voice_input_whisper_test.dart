import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_voice_input_whisper.dart';

/// Build a minimal WAV file. [samples] are interleaved by channel.
Uint8List buildWav({
  required List<num> samples,
  int sampleRate = 16000,
  int channels = 1,
  bool float32 = false,
  bool extraChunk = false,
}) {
  final bitsPerSample = float32 ? 32 : 16;
  final bytesPerSample = bitsPerSample ~/ 8;
  final dataLength = samples.length * bytesPerSample;
  final extraLength = extraChunk ? 8 + 4 : 0;
  final bytes = Uint8List(44 + extraLength + dataLength);
  final data = ByteData.view(bytes.buffer);
  void tag(int offset, String value) {
    bytes.setRange(offset, offset + 4, value.codeUnits);
  }

  tag(0, 'RIFF');
  data.setUint32(4, bytes.length - 8, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, float32 ? 3 : 1, Endian.little);
  data.setUint16(22, channels, Endian.little);
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, sampleRate * channels * bytesPerSample, Endian.little);
  data.setUint16(32, channels * bytesPerSample, Endian.little);
  data.setUint16(34, bitsPerSample, Endian.little);
  var offset = 36;
  if (extraChunk) {
    tag(offset, 'LIST');
    data.setUint32(offset + 4, 4, Endian.little);
    offset += 12;
  }
  tag(offset, 'data');
  data.setUint32(offset + 4, dataLength, Endian.little);
  offset += 8;
  for (var i = 0; i < samples.length; i++) {
    final pos = offset + i * bytesPerSample;
    if (float32) {
      data.setFloat32(pos, samples[i].toDouble(), Endian.little);
    } else {
      data.setInt16(pos, samples[i].toInt(), Endian.little);
    }
  }
  return bytes;
}

/// Create a sparse file of [length] bytes (presence checks only
/// stat the size, so tests need not write real model data).
void writeSparse(File file, int length) {
  final raf = file.openSync(mode: FileMode.write);
  raf.truncateSync(length);
  raf.closeSync();
}

void provisionFakeModel(Directory dir) {
  dir.createSync(recursive: true);
  for (final name in whisperModelFileNames) {
    writeSparse(
      File('${dir.path}/$name'),
      whisperModelExpectedBytes[name]!,
    );
  }
}

class FakeRecorder implements WhisperRecorder {
  FakeRecorder({required this.wavBytes, this.failStart = false});

  final Uint8List wavBytes;
  final bool failStart;
  String? path;
  int stopCalls = 0;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> start(String path) async {
    if (failStart) throw StateError('no microphone');
    this.path = path;
  }

  @override
  Future<String?> stop() async {
    stopCalls++;
    final p = path;
    if (p != null) await File(p).writeAsBytes(wavBytes);
    return p;
  }
}

void main() {
  group('wavToFloat32Mono', () {
    test('parses 16 kHz mono PCM16 and normalizes', () {
      final samples = wavToFloat32Mono(
        buildWav(samples: [0, 16384, -32768, 32767]),
      );
      expect(samples, isNotNull);
      expect(samples!.length, 4);
      expect(samples[0], 0);
      expect(samples[1], closeTo(0.5, 0.001));
      expect(samples[2], closeTo(-1.0, 0.001));
      expect(samples[3], closeTo(1.0, 0.001));
    });

    test('downmixes stereo by averaging', () {
      final samples = wavToFloat32Mono(
        buildWav(samples: [16384, -16384, 32767, 32767], channels: 2),
      );
      expect(samples!.length, 2);
      expect(samples[0], closeTo(0, 0.001));
      expect(samples[1], closeTo(1.0, 0.001));
    });

    test('parses float32 PCM and skips extra chunks', () {
      final samples = wavToFloat32Mono(
        buildWav(samples: [0.25, -0.5], float32: true, extraChunk: true),
      );
      expect(samples, [closeTo(0.25, 0.001), closeTo(-0.5, 0.001)]);
    });

    test('rejects wrong sample rate and non-WAV bytes', () {
      expect(
        wavToFloat32Mono(buildWav(samples: [0, 1], sampleRate: 44100)),
        isNull,
      );
      expect(wavToFloat32Mono(Uint8List.fromList(List.filled(100, 7))), isNull);
      expect(wavToFloat32Mono(Uint8List(10)), isNull);
    });
  });

  group('model file presence', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('whisper-test'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('missing or truncated files are not present', () {
      expect(whisperModelFilesPresent(dir), isFalse);
      provisionFakeModel(dir);
      expect(whisperModelFilesPresent(dir), isTrue);
      writeSparse(File('${dir.path}/tiny.en-decoder.int8.onnx'), 1024);
      expect(whisperModelFilesPresent(dir), isFalse);
    });

    test('extracts the three model files from a tar.bz2', () {
      const small = {
        'tiny.en-encoder.int8.onnx': 64,
        'tiny.en-decoder.int8.onnx': 64,
        'tiny.en-tokens.txt': 64,
      };
      final archive = Archive();
      for (final name in whisperModelFileNames) {
        final content = List<int>.filled(64, 42);
        archive.addFile(
          ArchiveFile('sherpa-onnx-whisper-tiny.en/$name', 64, content),
        );
      }
      // A file we do not want must be ignored, not extracted.
      archive.addFile(ArchiveFile(
        'sherpa-onnx-whisper-tiny.en/tiny.en-decoder.onnx',
        4,
        [1, 2, 3, 4],
      ));
      final tarball = File('${dir.path}/model.tar.bz2')
        ..writeAsBytesSync(
          BZip2Encoder().encode(TarEncoder().encode(archive)),
        );
      final dest = Directory('${dir.path}/whisper');
      expect(
        extractWhisperModelFiles(
          (tarball.path, dest.path),
          expectedBytes: small,
        ),
        isTrue,
      );
      for (final name in whisperModelFileNames) {
        expect(File('${dest.path}/$name').lengthSync(), 64);
      }
      expect(
        File('${dest.path}/tiny.en-decoder.onnx').existsSync(),
        isFalse,
      );
      // No partials or intermediate tar left behind.
      expect(
        dest.listSync().where((e) => e.path.contains('.part')),
        isEmpty,
      );
    });

    test('extract failure leaves no partial model files', () {
      final archive = Archive()
        ..addFile(ArchiveFile('unrelated.txt', 3, [1, 2, 3]));
      final tarball = File('${dir.path}/model.tar.bz2')
        ..writeAsBytesSync(
          BZip2Encoder().encode(TarEncoder().encode(archive)),
        );
      final dest = Directory('${dir.path}/whisper');
      expect(
        extractWhisperModelFiles((tarball.path, dest.path)),
        isFalse,
      );
      expect(whisperModelFilesPresent(dest), isFalse);
      expect(
        dest.listSync().where((e) => e.path.contains('.part')),
        isEmpty,
      );
    });
  });

  group('WhisperVoiceInput', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('whisper-input'));
    tearDown(() => dir.deleteSync(recursive: true));

    WhisperVoiceInput buildInput({
      FakeRecorder? recorder,
      WhisperTranscriber? transcriber,
      WhisperModelProvisioner? provisioner,
    }) {
      return WhisperVoiceInput(
        modelDir: dir,
        recorder: recorder ??
            FakeRecorder(
              wavBytes: buildWav(
                samples: List.filled(16000, 1000),
              ),
            ),
        transcriber: transcriber ?? (samples, modelDir) async => ' hello ',
        provisioner: provisioner ??
            (d) async {
              provisionFakeModel(d);
              return true;
            },
      );
    }

    test('initialize uses pre-provisioned files without downloading', () async {
      provisionFakeModel(dir);
      var provisioned = false;
      final input = buildInput(
        provisioner: (d) async {
          provisioned = true;
          return false;
        },
      );
      expect(await input.initialize(), isTrue);
      expect(input.available, isTrue);
      expect(provisioned, isFalse);
    });

    test('initialize provisions when missing, fails honestly', () async {
      expect(await buildInput().initialize(), isTrue);
      expect(whisperModelFilesPresent(dir), isTrue);

      final empty = Directory('${dir.path}/empty');
      final failing = WhisperVoiceInput(
        modelDir: empty,
        recorder: FakeRecorder(wavBytes: Uint8List(0)),
        transcriber: (samples, modelDir) async => '',
        provisioner: (d) async => false,
      );
      expect(await failing.initialize(), isFalse);
      expect(failing.available, isFalse);
    });

    test('stop transcribes and delivers exactly one final result', () async {
      provisionFakeModel(dir);
      final recorder = FakeRecorder(
        wavBytes: buildWav(samples: List.filled(16000, 1000)),
      );
      final input = buildInput(recorder: recorder);
      await input.initialize();
      final results = <(String, bool)>[];
      await input.startListening(
        onResult: (text, finalResult) => results.add((text, finalResult)),
        timeoutSecs: 60,
      );
      expect(input.listening, isTrue);
      await input.stop();
      expect(results, [('hello', true)]);
      expect(input.listening, isFalse);
      // The screen calls stop() again from its final-result handler.
      await input.stop();
      expect(results, [('hello', true)]);
      expect(recorder.stopCalls, 1);
    });

    test('timeout auto-stops and delivers the transcript', () async {
      provisionFakeModel(dir);
      final input = buildInput();
      await input.initialize();
      final results = <(String, bool)>[];
      await input.startListening(
        onResult: (text, finalResult) => results.add((text, finalResult)),
        timeoutSecs: 0.05,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(results, [('hello', true)]);
      expect(input.listening, isFalse);
    });

    test('too-short clip delivers empty without transcribing', () async {
      provisionFakeModel(dir);
      var transcribed = false;
      final input = buildInput(
        recorder: FakeRecorder(
          wavBytes: buildWav(samples: List.filled(100, 1000)),
        ),
        transcriber: (samples, modelDir) async {
          transcribed = true;
          return 'hallucinated';
        },
      );
      await input.initialize();
      final results = <(String, bool)>[];
      await input.startListening(
        onResult: (text, finalResult) => results.add((text, finalResult)),
        timeoutSecs: 60,
      );
      await input.stop();
      expect(results, [('', true)]);
      expect(transcribed, isFalse);
    });

    test('record start failure delivers empty and resets', () async {
      provisionFakeModel(dir);
      final input = buildInput(
        recorder: FakeRecorder(wavBytes: Uint8List(0), failStart: true),
      );
      await input.initialize();
      final results = <(String, bool)>[];
      await input.startListening(
        onResult: (text, finalResult) => results.add((text, finalResult)),
        timeoutSecs: 60,
      );
      expect(results, [('', true)]);
      expect(input.listening, isFalse);
    });

    test('startListening before initialize delivers empty', () async {
      final input = buildInput();
      final results = <(String, bool)>[];
      await input.startListening(
        onResult: (text, finalResult) => results.add((text, finalResult)),
        timeoutSecs: 60,
      );
      expect(results, [('', true)]);
    });
  });
}
