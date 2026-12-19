/// REAL Kokoro voice engine for the chat harness — on-device neural
/// TTS via `kokoro_tts_flutter` (Kokoro-82M through ONNX Runtime).
///
/// The package resolves from the local pub cache and this file
/// analyzes clean — there is no analyzer exclude. The engine IS
/// wired: the chat page passes `KokoroVoiceEngine()` to the
/// manager.
///
/// LOAD PATH — read from the real 0.2.0+1 source (2026-12-09), this
/// decides the whole asset design; the two paths are NOT symmetric:
///
///   * MODEL (`kokoro-v1.0.onnx`, 310 MB): file-path loading IS
///     supported. `OnnxModelRunner.initialize()` treats a path
///     starting with `assets/` as a bundle asset (copies it to a
///     temp file, then `createSession`), and any other path as a
///     plain file (`createSession(modelPath)` directly). So the
///     model downloads on first run into the app documents dir
///     (`<documents>/kokoro/kokoro-v1.0.onnx`) and the engine is
///     pointed at that file — same pattern as the Qwen GGUF. The
///     model is NOT a bundled asset and NOT in git.
///   * VOICES (`voices.json`): asset-bundle ONLY.
///     `Kokoro._loadVoices()` reads it with
///     `rootBundle.loadString(config.voicesPath)` — there is no
///     file-path branch. It MUST be a declared Flutter asset, so
///     `assets/voices.json` is bundled. It holds only the two
///     harness voices (`am_michael`, `af_heart`, 5.3 MB): the full
///     54-voice conversion is 144 MB and the harness never asks
///     for another voice id (see docs/voices.md).
///   * TOKENIZER (`assets/tokenizer_vocab.json`,
///     `assets/lexicon.json`): also asset-bundle only, loaded by
///     plain key — and the package's own copies do NOT satisfy
///     them, because a package's declared assets bundle under
///     `packages/kokoro_tts_flutter/assets/...` while the
///     tokenizer asks for the bare `assets/...` key. So the host
///     app must ship both files itself; they are copied verbatim
///     from the package into `assets/` (1.4 KB + 0.9 KB) and
///     declared in pubspec.yaml. Without them the tokenizer init
///     throws and the engine never becomes available.
///
/// Until the model is downloaded, the manager's probe fails and
/// the harness runs on system TTS and says so in the header.
/// `ensureModelReady()` provisions the model (downloaded file, or
/// the bundled asset if a build ever ships one); after it the
/// next `available` probe retries init with the new path.
///
/// WINDOWS: UNVERIFIED. The package's Android path is the proven
/// one; Windows support is inherited only from flutter_onnxruntime
/// (which lists windows) and has never been run on this tree.
/// Label it as such until a live Windows run proves it.
///
/// Playback: Kokoro returns raw samples, not audio output — the
/// engine writes a WAV (see [kokoroWavBytes] in chat_voices.dart)
/// to a temp file and plays it with media_kit (already a tree
/// dependency; no just_audio needed).
library;

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:kokoro_tts_flutter/kokoro_tts_flutter.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import 'chat_voices.dart';

/// Thrown when the Kokoro model cannot be provisioned. The reason
/// is plain operator-facing text.
class KokoroAssetsUnavailable implements Exception {
  KokoroAssetsUnavailable(this.reason);
  final String reason;

  @override
  String toString() => 'KokoroAssetsUnavailable: $reason';
}

/// Provisions the Kokoro model file — the download-or-stage step,
/// ported from the voice branch's `ChatKokoroModelStore` pattern
/// (stage-or-download, copy to the app documents dir, availability
/// probe) and adapted to what `kokoro_tts_flutter` actually loads
/// (see the file header: model by file path, voices by asset).
///
/// Resolution order in [resolveModelPath]: a downloaded model file
/// already on disk (size-checked) wins; a bundled
/// `assets/kokoro-v1.0.onnx` asset is the fallback for a build
/// that ships one; null when neither exists. [ensureModelReady]
/// adds the third step — a one-time download from the kokoro-onnx
/// releases — and verifies the download by size + SHA-256 before
/// it is trusted. A failed or interrupted download deletes the
/// partial file, so a retry re-downloads instead of trusting a
/// truncated model.
///
/// Pure file work plus one HTTP download; no native code, so tests
/// drive it with a fake bundle/client and a temp documents dir.
class KokoroAssetStore {
  KokoroAssetStore({
    required this.documentsDir,
    AssetBundle? bundle,
    http.Client? httpClient,
    this.downloadHeaderTimeout = const Duration(seconds: 30),
    this.downloadStallTimeout = const Duration(seconds: 60),
    String? modelUrl,
    int? expectedModelSizeBytes,
    String? expectedModelSha256,
  })  : _bundle = bundle ?? rootBundle,
        _http = httpClient ?? http.Client(),
        _ownsClient = httpClient == null,
        _modelUrl = modelUrl ?? modelDownloadUrl,
        _expectedSize = expectedModelSizeBytes ?? modelSizeBytes,
        _expectedSha = expectedModelSha256 ?? modelSha256;

  /// One-time download source (kokoro-onnx releases, same files
  /// the `kokoro_tts_flutter` README points at).
  static const String modelDownloadUrl =
      'https://github.com/thewh1teagle/kokoro-onnx/releases/download/'
      'model-files-v1.0/kokoro-v1.0.onnx';

  /// File the engine needs under [modelDir].
  static const String modelFileName = 'kokoro-v1.0.onnx';

  /// Bundled-asset fallback path, for a build that ships the
  /// model as a Flutter asset instead of downloading it.
  static const String modelAsset = 'assets/kokoro-v1.0.onnx';

  /// Bundled voices asset (two-voice subset — see docs/voices.md).
  static const String voicesAsset = 'assets/voices.json';

  /// Download size in bytes, measured from the release asset
  /// 2026-12-09 (325,532,387). A download that ends short fails
  /// verification instead of being trusted.
  static const int modelSizeBytes = 325532387;

  /// SHA-256 of the release asset, measured from the same
  /// download 2026-12-09 (kokoro-onnx publishes no hash, so this
  /// is the measured value — a download that does not match it
  /// is rejected and deleted).
  static const String modelSha256 =
      '7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5';

  final Directory documentsDir;
  final AssetBundle _bundle;
  final http.Client _http;
  final bool _ownsClient;
  final String _modelUrl;
  final int _expectedSize;
  final String _expectedSha;

  /// Longest the download request may take to connect and return
  /// response headers before it fails honestly instead of hanging
  /// `ensureModelReady` forever.
  final Duration downloadHeaderTimeout;

  /// Longest the download may go with no bytes arriving before it
  /// fails the same way. A slow-but-moving download is never cut
  /// off — only a stalled one.
  final Duration downloadStallTimeout;

  bool _cancelRequested = false;
  bool _downloading = false;

  /// True while a download is in flight.
  bool get isDownloading => _downloading;

  /// Model dir under the documents dir (`<documents>/kokoro/`).
  Directory get modelDir =>
      Directory('${documentsDir.path}${Platform.pathSeparator}kokoro');

  /// Full path of the downloaded model file.
  File get modelFile =>
      File('${modelDir.path}${Platform.pathSeparator}$modelFileName');

  /// True when a downloaded model file is present with the
  /// expected size. (Size only — the full SHA-256 is verified at
  /// download time; re-hashing 310 MB on every probe would stall
  /// page init.)
  bool get isModelDownloaded {
    final file = modelFile;
    if (!file.existsSync()) return false;
    try {
      return file.lengthSync() == _expectedSize;
    } catch (_) {
      return false;
    }
  }

  /// True when the model is bundled as a Flutter asset. Probed
  /// through the asset manifest, not by loading the file — loading
  /// a 310 MB asset just to ask whether it exists would read the
  /// whole model into memory.
  Future<bool> get isModelBundled async {
    try {
      final manifest = await AssetManifest.loadFromAssetBundle(_bundle);
      return manifest.listAssets().contains(modelAsset);
    } catch (_) {
      return false;
    }
  }

  /// The model path the engine should use: downloaded file first,
  /// bundled asset second, null when neither exists. A downloaded
  /// file with the wrong size is deleted (a truncated earlier
  /// download) so a later [ensureModelReady] re-downloads it.
  Future<String?> resolveModelPath() async {
    final file = modelFile;
    if (file.existsSync()) {
      try {
        if (await file.length() == _expectedSize) return file.path;
      } catch (_) {}
      try {
        await file.delete();
      } catch (_) {}
    }
    if (await isModelBundled) return modelAsset;
    return null;
  }

  /// Make a model path available, by whatever route works:
  /// already there, bundled asset, else a one-time download.
  /// Returns the model path. Throws [KokoroAssetsUnavailable]
  /// with a plain reason when nothing works.
  ///
  /// Reentrancy guard: a second call while a download is in
  /// flight joins the SAME future instead of starting a second
  /// download at the same `.part` file. The guard is set
  /// synchronously, before the first await, so two calls made
  /// back-to-back cannot both slip through.
  Future<String> ensureModelReady({
    void Function(double fraction, String label)? onProgress,
  }) {
    final inFlight = _inFlightEnsure;
    if (inFlight != null) return inFlight;
    final future = _ensureModelReadyInner(onProgress);
    _inFlightEnsure = future;
    return future;
  }

  Future<String>? _inFlightEnsure;

  Future<String> _ensureModelReadyInner(
    void Function(double fraction, String label)? onProgress,
  ) async {
    try {
      final existing = await resolveModelPath();
      if (existing != null) return existing;
      await _downloadModel(onProgress);
      return modelFile.path;
    } finally {
      // Clear the guard when the flight lands (success or
      // failure) so a later call starts fresh. Clearing here —
      // inside the flight itself, not in a whenComplete wrapper —
      // leaves no unlistened future behind to rethrow the error.
      _inFlightEnsure = null;
    }
  }

  /// Cancel an in-flight download (no-op otherwise). The partial
  /// file is deleted and the download reports cancelled, so the
  /// button — and a retry — come back. A download stalled between
  /// bytes is also cut off by [downloadStallTimeout] without a
  /// cancel.
  void cancelDownload() {
    if (!_downloading) return;
    _cancelRequested = true;
    if (_ownsClient) _http.close();
  }

  Future<void> _downloadModel(
    void Function(double fraction, String label)? onProgress,
  ) async {
    _cancelRequested = false;
    _downloading = true;
    final partPath = '${modelFile.path}.part';
    final partFile = File(partPath);
    try {
      await modelDir.create(recursive: true);
      final request = http.Request('GET', Uri.parse(_modelUrl));
      final response = await _http
          .send(request)
          .timeout(downloadHeaderTimeout, onTimeout: () {
        throw TimeoutException(
          'voice model download did not connect within '
          '${downloadHeaderTimeout.inSeconds}s',
        );
      });
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Voice model download returned HTTP ${response.statusCode}',
        );
      }
      final total = response.contentLength ?? -1;
      var received = 0;
      final sink = partFile.openWrite();
      try {
        await for (final chunk
            in response.stream.timeout(downloadStallTimeout)) {
          if (_cancelRequested) throw const _DownloadCancelled();
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) {
            onProgress?.call(
              received / total,
              'Downloading the Kokoro voice model…',
            );
          }
        }
      } finally {
        await sink.close();
      }
      if (total > 0 && received != total) {
        throw const HttpException('Voice model download ended short.');
      }
      if (!await _verifyFile(partFile)) {
        throw const FormatException(
          'Downloaded voice model failed its size/SHA-256 check.',
        );
      }
      await partFile.rename(modelFile.path);
    } on _DownloadCancelled {
      await partFile.delete().catchError((_) => partFile);
      throw KokoroAssetsUnavailable('Voice model download cancelled.');
    } catch (e) {
      await partFile.delete().catchError((_) => partFile);
      if (_cancelRequested) {
        throw KokoroAssetsUnavailable('Voice model download cancelled.');
      }
      throw KokoroAssetsUnavailable(
        'The voice model isn’t installed and the download failed '
        '($e). Spoken replies stay on system TTS — text still works.',
      );
    } finally {
      _downloading = false;
    }
  }

  /// Stream the file through SHA-256 and compare with the
  /// expected hash. Size is checked first (cheap reject).
  Future<bool> _verifyFile(File file) async {
    if (await file.length() != _expectedSize) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == _expectedSha;
  }
}

class _DownloadCancelled implements Exception {
  const _DownloadCancelled();
}

/// Kokoro implementation of [ChatVoiceEngine].
///
/// `available` is true only after a successful `initialize()` —
/// which loads the ONNX model (downloaded file, or the bundled
/// asset) and the voices file from assets. Missing assets, a
/// corrupt model, or an unsupported platform all surface here as
/// `false`, never as a crash; the manager then speaks through
/// system TTS instead.
class KokoroVoiceEngine implements ChatVoiceEngine {
  KokoroVoiceEngine({
    this.modelPath = 'assets/kokoro-v1.0.onnx',
    this.voicesPath = 'assets/voices.json',
    this.assetStore,
    Player Function()? playerFactory,
  }) : _playerFactory = playerFactory ?? Player.new;

  /// Bundled-asset path of the ONNX model. Used only when no
  /// asset store can be built (unit tests that construct the
  /// engine with explicit paths); at runtime the store resolves
  /// the downloaded file first and this path is the fallback.
  final String modelPath;

  /// Asset path of the voices file (voices.json, two-voice subset;
  /// see docs/voices.md). The package loads it from the asset
  /// bundle only — there is no file-path form.
  final String voicesPath;

  /// Model provisioning. When null the engine builds a default
  /// store rooted at the app documents dir on first use.
  final KokoroAssetStore? assetStore;

  final Player Function() _playerFactory;

  Kokoro? _kokoro;
  Player? _player;
  int _generation = 0;

  @override
  bool get provisioning => false;
  @override
  bool get provisionFailed => false;
  bool _initAttempted = false;
  bool _initialized = false;
  String? _provisionedModelPath;
  KokoroAssetStore? _defaultStore;

  @override
  String get engineName => 'Kokoro';

  /// Provision the model file (download it on first run when
  /// neither a downloaded file nor a bundled asset exists) and
  /// reset the init probe so the next [available] check retries
  /// with the new path. Returns true when a model path is ready.
  /// Never throws — a failure just means system TTS keeps
  /// speaking. The screen's download affordance calls this (it
  /// holds this engine — see _kokoroDownloadButton in the chat
  /// harness screen); see docs/voices.md for the model source.
  Future<bool> ensureModelReady({
    void Function(double fraction, String label)? onProgress,
  }) async {
    try {
      final store = assetStore ?? await _defaultStoreOrNull();
      if (store == null) return false;
      final path =
          await store.ensureModelReady(onProgress: onProgress);
      _provisionedModelPath = path;
      _initAttempted = false;
      _initialized = false;
      _kokoro = null;
      return true;
    } catch (e) {
      debugPrint('Kokoro voice: model provisioning failed: $e');
      return false;
    }
  }

  /// Cancel an in-flight model download started by
  /// [ensureModelReady]. No-op when nothing is downloading.
  /// The screen's CANCEL button calls this; the awaited
  /// [ensureModelReady] then completes with false and the screen
  /// resets its download state.
  void cancelDownload() {
    (assetStore ?? _defaultStore)?.cancelDownload();
  }

  /// True while a model download started by [ensureModelReady]
  /// is in flight (store-owned; false when no store exists).
  bool get isDownloading =>
      (assetStore ?? _defaultStore)?.isDownloading ?? false;

  Future<KokoroAssetStore?> _defaultStoreOrNull() async {
    final cached = _defaultStore;
    if (cached != null) return cached;
    try {
      final dir = await getApplicationDocumentsDirectory();
      final store = KokoroAssetStore(documentsDir: dir);
      _defaultStore = store;
      return store;
    } catch (e) {
      debugPrint('Kokoro voice: documents dir unavailable: $e');
      return null;
    }
  }

  /// The model path init should use: a provisioned download
  /// first, else the store's resolution (downloaded file, then
  /// bundled asset), else the constructor path when no store can
  /// be built. Null when no model exists anywhere.
  Future<String?> _effectiveModelPath() async {
    final provisioned = _provisionedModelPath;
    if (provisioned != null) return provisioned;
    final store = assetStore ?? await _defaultStoreOrNull();
    if (store == null) return modelPath;
    return store.resolveModelPath();
  }

  @override
  Future<bool> get available async {
    if (_initialized) return true;
    if (_initAttempted) return false;
    _initAttempted = true;
    try {
      final resolvedModelPath = await _effectiveModelPath();
      if (resolvedModelPath == null) {
        debugPrint(
            'Kokoro voice: model not installed (no downloaded file, '
            'no bundled asset) — system TTS will speak instead');
        return false;
      }
      final kokoro = Kokoro(
        KokoroConfig(modelPath: resolvedModelPath, voicesPath: voicesPath),
      );
      await kokoro.initialize();
      _kokoro = kokoro;
      _initialized = true;
      return true;
    } catch (e) {
      debugPrint('Kokoro voice: initialize failed: $e');
      return false;
    }
  }

  @override
  Future<void> speak(String text, ChatVoiceProfile profile) async {
    final gen = _generation;
    if (!await available) {
      throw StateError(
          'Kokoro voice engine unavailable (model assets missing or init failed)');
    }
    final kokoro = _kokoro!;
    final result = await kokoro.createTTS(
      text: text,
      voice: profile.kokoroVoiceId,
      speed: profile.kokoroSpeed,
      lang: 'en-us',
    );
    if (gen != _generation) throw const VoiceStoppedException();
    final pcm = result.toInt16PCM();
    if (pcm.isEmpty) throw StateError('Kokoro returned empty audio');
    final wav = kokoroWavBytes(pcm, result.sampleRate);
    final dir = await getTemporaryDirectory();
    final file = File(
        '${dir.path}/chat_voice_kokoro_${DateTime.now().microsecondsSinceEpoch}_$gen.wav');
    await file.writeAsBytes(wav);
    if (gen != _generation) {
      try { await file.delete(); } catch (_) {}
      throw const VoiceStoppedException();
    }
    final player = _player ??= _playerFactory();
    await player.open(Media('file://${file.path}'), play: true);
    // Wait for playback to finish (or give up after the audio
    // duration + 15 s, so a stuck player never wedges the queue).
    final timeout = Duration(
        seconds: result.duration.ceil() + 15);
    try {
      await player.stream.completed
          .firstWhere((done) => done)
          .timeout(timeout);
    } on TimeoutException {
      debugPrint('Kokoro voice: playback completion timed out; continuing');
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
