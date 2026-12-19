/// Chat voices tests: profile list, persisted selection, engine
/// fallback, and the WAV encoder. No real ONNX model, no network,
/// no platform channels beyond the SharedPreferences mock — except
/// the Kokoro store tests, which use a fake HTTP client and a temp
/// documents dir, and the staged-asset tests, which read the
/// bundled files through rootBundle.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/screens/chat_harness_screen.dart';
import 'package:outride/services/chat_autopilot.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_speech.dart';
import 'package:outride/services/chat_voice_input.dart';
import 'package:outride/services/chat_voices.dart';
import 'package:outride/services/chat_voices_kokoro.dart';
import 'package:outride/services/voice_alert_service.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

import 'chat_harness_test.dart' show FakeClassifier, FakeSurface;

class _FakeEngine implements ChatVoiceEngine {
  @override
  bool get provisioning => false;
  @override
  bool get provisionFailed => false;
  _FakeEngine({required String name, this.isAvailable = true})
      : engineName = name;

  @override
  final String engineName;
  final bool isAvailable;

  final List<(String, ChatVoiceProfile)> spoken = [];
  int stops = 0;
  bool failNext = false;

  String get name => engineName;

  @override
  Future<bool> get available async => isAvailable;

  @override
  Future<void> speak(String text, ChatVoiceProfile profile) async {
    if (failNext) {
      failNext = false;
      throw StateError('engine failed');
    }
    spoken.add((text, profile));
  }

  @override
  Future<void> stop() async {
    stops++;
  }
}

class _RecordingSynthesizer implements VoiceSynthesizer {
  final List<String> spoken = [];
  final List<double> rates = [];

  @override
  Future<void> setSpeechRate(double rate) async {
    rates.add(rate);
  }

  @override
  Future<void> speak(String text) async {
    spoken.add(text);
  }

  @override
  Future<void> stop() async {}
}

/// Fake asset bundle: only the asset keys in [manifestAssets]
/// appear in the manifest; every load throws. Lets the store's
/// bundled-asset probe run without a real 310 MB model.
class _FakeBundle extends AssetBundle {
  _FakeBundle({this.manifestAssets = const {}});

  final Set<String> manifestAssets;

  @override
  Future<ByteData> load(String key) async {
    throw FlutterError('asset not bundled: $key');
  }

  @override
  Future<T> loadStructuredData<T>(
    String key,
    Future<T> Function(String value) parser,
  ) async {
    if (key == 'AssetManifest.json') {
      return parser(
        jsonEncode({for (final a in manifestAssets) a: [a]}),
      );
    }
    throw FlutterError('asset not bundled: $key');
  }

  @override
  Future<T> loadStructuredBinaryData<T>(
    String key,
    FutureOr<T> Function(ByteData data) parser,
  ) async {
    // AssetManifest.loadFromAssetBundle reads 'AssetManifest.bin'
    // through here, StandardMessageCodec-encoded.
    if (key == 'AssetManifest.bin') {
      final data = <Object?, Object?>{
        for (final a in manifestAssets)
          a: [
            <Object?, Object?>{'asset': a, 'dpr': 1.0},
          ],
      };
      final encoded = const StandardMessageCodec().encodeMessage(data)!;
      return parser(encoded);
    }
    throw FlutterError('asset not bundled: $key');
  }
}

/// Fake HTTP client returning one fixed body. Records whether a
/// request was made, so tests can prove no download happened.
class _FakeHttpClient extends http.BaseClient {
  _FakeHttpClient({required this.body, this.statusCode = HttpStatus.ok});

  final List<int> body;
  final int statusCode;
  int requests = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests++;
    return http.StreamedResponse(
      Stream.value(body),
      statusCode,
      contentLength: body.length,
      request: request,
    );
  }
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

  group('profiles', () {
    test('exactly the two picks: Roscoe male default + female', () {
      expect(chatVoiceProfiles.length, 2);
      expect(chatVoiceProfiles[0], roscoeVoiceProfile);
      expect(chatVoiceProfiles[1], roscoeFemaleVoiceProfile);
      expect(roscoeVoiceProfile.kokoroVoiceId, 'am_michael');
      expect(roscoeVoiceProfile.isFemale, isFalse);
      expect(roscoeFemaleVoiceProfile.kokoroVoiceId, 'af_heart');
      expect(roscoeFemaleVoiceProfile.isFemale, isTrue);
      // Both profiles speak at the steady 0.85 pace (1.0 was
      // reported way too fast live, 2026-12-11).
      expect(roscoeVoiceProfile.kokoroSpeed, 0.85);
      expect(roscoeFemaleVoiceProfile.kokoroSpeed, 0.85);
      // The two profiles must be distinguishable by id and voice.
      expect(roscoeVoiceProfile.id, isNot(roscoeFemaleVoiceProfile.id));
      expect(roscoeVoiceProfile.kokoroVoiceId,
          isNot(roscoeFemaleVoiceProfile.kokoroVoiceId));
    });
  });

  group('picker persistence', () {
    test('defaults to Roscoe when nothing is stored', () async {
      final picker = ChatVoicePicker();
      await picker.load();
      expect(picker.selected, roscoeVoiceProfile);
    });

    test('selection persists across picker instances', () async {
      final picker = ChatVoicePicker();
      await picker.load();
      await picker.select(roscoeFemaleVoiceProfile);
      final reloaded = ChatVoicePicker();
      await reloaded.load();
      expect(reloaded.selected, roscoeFemaleVoiceProfile);
    });

    test('unknown stored id falls back to the default', () async {
      SharedPreferences.setMockInitialValues(
          {ChatVoicePicker.prefsKey: 'no-such-voice'});
      final picker = ChatVoicePicker();
      await picker.load();
      expect(picker.selected, roscoeVoiceProfile);
    });

    test('selectById rejects unknown ids without changing selection',
        () async {
      final picker = ChatVoicePicker();
      await picker.load();
      expect(await picker.selectById('nope'), isFalse);
      expect(picker.selected, roscoeVoiceProfile);
      expect(await picker.selectById('roscoe-female'), isTrue);
      expect(picker.selected, roscoeFemaleVoiceProfile);
    });
  });

  group('manager engine selection', () {
    test('system TTS when no Kokoro engine is wired in', () async {
      final system = _FakeEngine(name: 'System TTS');
      final manager = ChatVoiceManager(systemEngine: system);
      await manager.init();
      expect(manager.kokoroAvailable, isFalse);
      expect(manager.nextEngineName, 'System TTS');
      expect(manager.engineLabel, 'System TTS · system voice');
      await manager.speak('hello');
      expect(system.spoken, hasLength(1));
      expect(system.spoken.first.$1, 'hello');
      expect(system.spoken.first.$2, roscoeVoiceProfile);
      expect(manager.lastEngineName, 'System TTS');
    });

    test('Kokoro when its engine is available; picker returns the right voice id',
        () async {
      final kokoro = _FakeEngine(name: 'Kokoro');
      final system = _FakeEngine(name: 'System TTS');
      final manager = ChatVoiceManager(
        kokoroEngine: kokoro,
        systemEngine: system,
      );
      await manager.init();
      expect(manager.kokoroAvailable, isTrue);
      expect(manager.nextEngineName, 'Kokoro');
      await manager.selectProfile(roscoeFemaleVoiceProfile);
      await manager.speak('hello');
      expect(kokoro.spoken, hasLength(1));
      expect(kokoro.spoken.first.$2.kokoroVoiceId, 'af_heart');
      expect(system.spoken, isEmpty);
      expect(manager.lastEngineName, 'Kokoro');
      expect(manager.engineLabel, 'Kokoro · af_heart');
    });

    test('Kokoro failure falls back to system TTS in the same speak',
        () async {
      final kokoro = _FakeEngine(name: 'Kokoro')..failNext = true;
      final system = _FakeEngine(name: 'System TTS');
      final manager = ChatVoiceManager(
        kokoroEngine: kokoro,
        systemEngine: system,
      );
      await manager.init();
      await manager.speak('hello');
      expect(system.spoken, hasLength(1));
      expect(manager.lastEngineName, 'System TTS');
    });

    test('both engines failing throws (so ChatSpeech can retry)',
        () async {
      final kokoro = _FakeEngine(name: 'Kokoro')..failNext = true;
      final system = _FakeEngine(name: 'System TTS')..failNext = true;
      final manager = ChatVoiceManager(
        kokoroEngine: kokoro,
        systemEngine: system,
      );
      await manager.init();
      expect(() => manager.speak('hello'), throwsStateError);
    });

    test('Kokoro engine reporting unavailable falls back to system',
        () async {
      final kokoro = _FakeEngine(name: 'Kokoro', isAvailable: false);
      final system = _FakeEngine(name: 'System TTS');
      final manager = ChatVoiceManager(
        kokoroEngine: kokoro,
        systemEngine: system,
      );
      await manager.init();
      expect(manager.kokoroAvailable, isFalse);
      await manager.speak('hello');
      expect(system.spoken, hasLength(1));
      expect(kokoro.spoken, isEmpty);
    });
  });

  group('system TTS engine', () {
    test('speaks at a steady pace through the synthesizer', () async {
      final synth = _RecordingSynthesizer();
      final engine = SystemTtsVoiceEngine(synthesizer: synth);
      expect(engine.engineName, 'System TTS');
      expect(await engine.available, isTrue);
      await engine.speak('hello', roscoeFemaleVoiceProfile);
      expect(synth.spoken, ['hello']);
      // flutter_tts: 0.5 is normal, 1.0 is 1.5x on Windows.
      // 0.35 ≈ 0.85x steady pace.
      expect(synth.rates, [0.35]);
    });
  });

  group('ChatVoiceSynthesizer adapter', () {
    test('ChatSpeech speaks through the manager in the selected voice',
        () async {
      final system = _FakeEngine(name: 'System TTS');
      final manager = ChatVoiceManager(systemEngine: system);
      await manager.init();
      await manager.selectProfile(roscoeFemaleVoiceProfile);
      final speech = ChatSpeech(
        synthesizer: ChatVoiceSynthesizer(manager),
        retryBackoff: Duration.zero,
      );
      expect(await speech.speak('harness reply'), isTrue);
      expect(system.spoken, hasLength(1));
      expect(system.spoken.first.$2, roscoeFemaleVoiceProfile);
    });
  });

  group('WAV encoder', () {
    test('produces a valid 16-bit mono RIFF header', () {
      final pcm = Int16List.fromList([0, 1000, -1000, 32767]);
      final wav = kokoroWavBytes(pcm, 24000);
      expect(wav.length, 44 + 8);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
      expect(String.fromCharCodes(wav.sublist(12, 16)), 'fmt ');
      final data = ByteData.sublistView(wav);
      expect(data.getUint32(4, Endian.little), 36 + 8);
      expect(data.getUint16(20, Endian.little), 1); // PCM
      expect(data.getUint16(22, Endian.little), 1); // mono
      expect(data.getUint32(24, Endian.little), 24000);
      expect(data.getUint16(34, Endian.little), 16); // bits
      expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
      expect(data.getUint32(40, Endian.little), 8);
      // Samples round-trip: 1000 -> 0x03E8 little-endian.
      expect(wav[46], 0xE8);
      expect(wav[47], 0x03);
    });
  });

  group('staged Kokoro assets', () {
    test('voices.json resolves and holds exactly the two harness voices',
        () async {
      final jsonString = await rootBundle.loadString('assets/voices.json');
      final data = jsonDecode(jsonString) as Map<String, dynamic>;
      expect(data.keys.toSet(), {'am_michael', 'af_heart'});
      // Shaped the way the package's _loadVoices expects: one
      // style vector per token count (510), each wrapped once —
      // the npz arrays are (510, 1, 256), and the package unwraps
      // the single-element middle list.
      for (final id in ['am_michael', 'af_heart']) {
        final vectors = data[id] as List<dynamic>;
        expect(vectors.length, 510);
        final wrapped = vectors.first as List<dynamic>;
        expect(wrapped.length, 1);
        expect((wrapped.first as List<dynamic>).length, 256);
      }
    });

    test('tokenizer files resolve from the app asset bundle', () async {
      // The package loads these by plain asset key, so the host
      // app must ship them — a missing file fails the engine init.
      final vocab =
          await rootBundle.loadString('assets/tokenizer_vocab.json');
      expect((jsonDecode(vocab) as Map<String, dynamic>).isNotEmpty,
          isTrue);
      final lexicon = await rootBundle.loadString('assets/lexicon.json');
      expect((jsonDecode(lexicon) as Map<String, dynamic>).isNotEmpty,
          isTrue);
    });
  });

  group('KokoroAssetStore', () {
    late Directory docs;

    setUp(() async {
      docs = await Directory.systemTemp.createTemp('kokoro-store-');
    });

    tearDown(() async {
      if (await docs.exists()) await docs.delete(recursive: true);
    });

    // Small stand-in model bytes so the tests never touch the
    // real 310 MB file; size + SHA are injected to match.
    List<int> modelBytes([int seed = 7]) =>
        List<int>.generate(64, (i) => (seed + i) % 256);

    KokoroAssetStore store({
      AssetBundle? bundle,
      http.Client? client,
      List<int>? bytes,
    }) {
      final b = bytes ?? modelBytes();
      return KokoroAssetStore(
        documentsDir: docs,
        bundle: bundle ?? _FakeBundle(),
        httpClient: client ?? _FakeHttpClient(body: b),
        expectedModelSizeBytes: b.length,
        expectedModelSha256: sha256.convert(b).toString(),
      );
    }

    test('resolves the downloaded model file when present', () async {
      final bytes = modelBytes();
      final s = store(bytes: bytes);
      await s.modelDir.create(recursive: true);
      await s.modelFile.writeAsBytes(bytes);
      expect(s.isModelDownloaded, isTrue);
      expect(await s.resolveModelPath(), s.modelFile.path);
      expect(await s.ensureModelReady(), s.modelFile.path);
    });

    test('a wrong-size downloaded file is deleted, resolves to null',
        () async {
      final s = store();
      await s.modelDir.create(recursive: true);
      await s.modelFile.writeAsBytes([1, 2, 3]);
      expect(await s.resolveModelPath(), isNull);
      expect(await s.modelFile.exists(), isFalse);
    });

    test('resolves the bundled asset when no download exists',
        () async {
      final s = store(
        bundle: _FakeBundle(
          manifestAssets: {KokoroAssetStore.modelAsset},
        ),
      );
      expect(s.isModelDownloaded, isFalse);
      expect(await s.isModelBundled, isTrue);
      expect(
        await s.resolveModelPath(),
        KokoroAssetStore.modelAsset,
      );
      expect(await s.ensureModelReady(), KokoroAssetStore.modelAsset);
    });

    test('no model anywhere resolves to null (system TTS keeps speaking)',
        () async {
      final s = store();
      expect(await s.isModelBundled, isFalse);
      expect(await s.resolveModelPath(), isNull);
    });

    test('downloads the model, verifies it, and reports progress',
        () async {
      final bytes = modelBytes(11);
      final client = _FakeHttpClient(body: bytes);
      final s = store(client: client, bytes: bytes);
      final fractions = <double>[];
      final path = await s.ensureModelReady(
        onProgress: (fraction, label) => fractions.add(fraction),
      );
      expect(path, s.modelFile.path);
      expect(await s.modelFile.exists(), isTrue);
      expect(await s.modelFile.length(), bytes.length);
      expect(await File('$path.part').exists(), isFalse);
      expect(fractions, isNotEmpty);
      expect(fractions.last, 1.0);
    });

    test('a failed download deletes the partial file and throws plainly',
        () async {
      final client = _FakeHttpClient(body: [], statusCode: 404);
      final s = store(client: client);
      expect(
        () => s.ensureModelReady(),
        throwsA(isA<KokoroAssetsUnavailable>()),
      );
      expect(await s.modelFile.exists(), isFalse);
      expect(await File('${s.modelFile.path}.part').exists(), isFalse);
    });

    test('concurrent ensureModelReady calls share one download', () async {
      final bytes = modelBytes(11);
      final client = _FakeHttpClient(body: bytes);
      final s = store(client: client, bytes: bytes);
      final results = await Future.wait([
        s.ensureModelReady(),
        s.ensureModelReady(),
      ]);
      expect(results, [s.modelFile.path, s.modelFile.path]);
      expect(client.requests, 1);
    });

    test('ensureModelReady never re-downloads a verified model',
        () async {
      final bytes = modelBytes(3);
      final client = _FakeHttpClient(body: bytes);
      final s = store(client: client, bytes: bytes);
      await s.modelDir.create(recursive: true);
      await s.modelFile.writeAsBytes(bytes);
      expect(await s.ensureModelReady(), s.modelFile.path);
      expect(client.requests, 0);
    });
  });

  group('Kokoro engine without a model', () {
    test('reports unavailable and the manager falls back, labelled',
        () async {
      final docs =
          await Directory.systemTemp.createTemp('kokoro-engine-');
      addTearDown(() async {
        if (await docs.exists()) await docs.delete(recursive: true);
      });
      final store = KokoroAssetStore(
        documentsDir: docs,
        bundle: _FakeBundle(),
      );
      final engine = KokoroVoiceEngine(assetStore: store);
      expect(await engine.available, isFalse);
      final system = _FakeEngine(name: 'System TTS');
      final manager = ChatVoiceManager(
        kokoroEngine: engine,
        systemEngine: system,
      );
      await manager.init();
      expect(manager.kokoroAvailable, isFalse);
      expect(manager.nextEngineName, 'System TTS');
      await manager.speak('hello');
      expect(system.spoken, hasLength(1));
      expect(manager.lastEngineName, 'System TTS');
    });
  });

  group('Kokoro engine download state', () {
    test('cancelDownload is a no-op when nothing is downloading',
        () async {
      final docs =
          await Directory.systemTemp.createTemp('kokoro-cancel-');
      addTearDown(() async {
        if (await docs.exists()) await docs.delete(recursive: true);
      });
      final store = KokoroAssetStore(
        documentsDir: docs,
        bundle: _FakeBundle(),
        httpClient: _FakeHttpClient(body: [], statusCode: 404),
      );
      final engine = KokoroVoiceEngine(assetStore: store);
      expect(engine.isDownloading, isFalse);
      engine.cancelDownload();
      expect(engine.isDownloading, isFalse);
      // No model anywhere and the download fails closed: the
      // engine reports false, never throws, and stays idle.
      expect(await engine.ensureModelReady(), isFalse);
      expect(engine.isDownloading, isFalse);
    });
  });

  group('voice picker widget', () {
    testWidgets('picker switches profile and the header label follows',
        (tester) async {
      final controller = await _pageController();
      final appState = AppState();
      addTearDown(controller.dispose);
      addTearDown(appState.dispose);
      final manager = ChatVoiceManager(
        systemEngine: _FakeEngine(name: 'System TTS'),
      );
      await manager.init();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatHarnessPage(
            state: appState,
            controller: controller,
            voiceInput: UnavailableVoiceInput(),
            speech: ChatSpeech(synthesizer: _RecordingSynthesizer()),
            autopilot: ChatAutopilot(
              profile: MachineProfile(
                osLabel: 'Linux',
                identified: false,
                phoneTierActive: false,
                unavailableSources: const [],
              ),
            ),
            voiceManager: manager,
          ),
        ),
      );
      await tester.pump();
      expect(
        find.textContaining('VOICE: ROSCOE — SYSTEM TTS'),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('CHANGE VOICE'));
      // Let the popup menu finish opening before tapping an item.
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      await tester.ensureVisible(find.textContaining('Roscoe (female)'));
      await tester.tap(find.textContaining('Roscoe (female)'));
      await tester.pump();

      expect(manager.selectedProfile, roscoeFemaleVoiceProfile);
      expect(
        find.textContaining('VOICE: ROSCOE (FEMALE)'),
        findsOneWidget,
      );
    });
  });

  group('kokoro download button', () {
    testWidgets('appears without a model and tapping it does not crash',
        (tester) async {
      final controller = await _pageController();
      final appState = AppState();
      addTearDown(controller.dispose);
      addTearDown(appState.dispose);
      // No injected voiceManager: the page builds its own manager
      // + Kokoro engine, exactly as the shipped page does.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: ChatHarnessPage(
            state: appState,
            controller: controller,
            voiceInput: UnavailableVoiceInput(),
            speech: ChatSpeech(synthesizer: _RecordingSynthesizer()),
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
      expect(
        find.textContaining('DOWNLOAD KOKORO VOICE MODEL'),
        findsOneWidget,
      );

      // The documents dir is unavailable in tests, so provisioning
      // fails closed — the point is the tap never throws and the
      // page stays alive for a retry.
      await tester.tap(find.textContaining('DOWNLOAD KOKORO VOICE MODEL'));
      await tester.pump();
      expect(find.textContaining('VOICE:'), findsWidgets);
    });
  });
}
