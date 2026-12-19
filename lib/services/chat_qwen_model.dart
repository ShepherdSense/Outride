/// Qwen 2.5 1.5B "heretic" as the JevAction producer for the chat
/// harness — model identity, on-device engine, download manager,
/// prompt, and the JSON schema the model must match.
///
/// The model is a LANGUAGE layer only. It never decides anything:
/// its output is one JevAction JSON object, and the harness
/// executor validates EVERY field against the action schema, the
/// allowlist, and the hard guards BEFORE executing anything
/// (see chat_harness.dart). A malformed, out-of-range, or
/// out-of-scope model answer is rejected whole and the turn falls
/// back to the rule-based parser — never partially executed.
///
/// Model identity (verified live against the Hugging Face API,
/// 2026-12-09; NOT the short local name in the Fly Box notes):
///   repo:     saidutta69/Qwen2.5-1.5B-Instruct-heretic
///   file:     Qwen2.5-1.5B-Instruct-heretic-Q4_K_M.gguf
///   size:     986,048,736 bytes (~986 MB)
///   sha256:   76d6e62551937fcd4cbcdf9664459cc7c87d08b3570150c6d03161a0233bb0c3
///   license:  Apache-2.0 (base Qwen2.5-1.5B-Instruct)
///   picked:   Jeremy, Dec 9 2026 — the Fly Box small-model eval
///             winner. "Heretic" is the author's abliteration
///             (refusal behaviour removed from the weights); it
///             changes what the model will SAY, never what the
///             harness will DO — product boundaries are held by
///             the executor, not the model.
///
/// Abliteration CONFIRMED (Jeremy, Dec 9 2026, verified live on
/// Hugging Face — no further verification needed): produced with
/// Heretic v1.2.0 directional ablation; refusal behaviour is
/// suppressed via targeted weight edits, base knowledge and
/// instruction-following largely intact (repo tags: heretic,
/// abliterated, uncensored, decensored). Consequence for this
/// build: a prompt-level refusal instruction is best-effort on
/// this model — the not-breaking lives in the execution harness
/// (validate before applying, catch/log, undoable where
/// possible), not in the model. That harness is the code-exec
/// branch's scope, not this branch's.
///
/// Engine: fllama_cpp ^1.5.1 — llama.cpp in-process via FFI, with
/// prebuilt native libraries for Windows x64 and Android arm64
/// downloaded by the package's build hook from its GitHub
/// releases (no native build on the build machine; source build
/// is the fallback). In-process, not a sidecar server: no
/// loopback port, no second process to babysit. CPU-only by
/// default (numGpuLayers 0): deterministic across devices and
/// no GPU-memory surprises on phones; GPU offload is a later
/// tuning knob, not a default.
///
/// Download: the ~1 GB file is NEVER bundled and NEVER committed
/// (*.gguf is git-ignored). It is downloaded once, on first run,
/// from Hugging Face into the app documents directory, SHA-256
/// verified before use, and a failed or interrupted download
/// degrades to the rule-based fallback — never a crash, never a
/// half-verified model.
///
/// What remains UNPROVEN live (see docs/chat-harness.md): on-device
/// inference speed, per-turn model-load behaviour of fllamaChat,
/// and the download path on a real phone/PC.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:fllama_cpp/fllama_cpp.dart';
import 'package:flutter/foundation.dart';

import 'chat_harness.dart';
import 'chat_training_pack.dart';

// ------------------------------------------------------------------
// Model identity — verified against the Hugging Face API.
// ------------------------------------------------------------------

/// Hugging Face repo id for Jeremy's picked model.
const String qwenModelRepo = 'saidutta69/Qwen2.5-1.5B-Instruct-heretic';

/// Exact GGUF file name in that repo. NOTE: this is NOT the short
/// `qwen25-15b-heretic-Q4_K_M.gguf` name in the Fly Box eval
/// notes — that was the eval crew's local rename. The file on
/// Hugging Face carries the full repo-prefixed name.
const String qwenModelFile =
    'Qwen2.5-1.5B-Instruct-heretic-Q4_K_M.gguf';

/// Exact byte size from the Hugging Face API (LFS metadata).
const int qwenModelSizeBytes = 986048736;

/// SHA-256 from the Hugging Face API (LFS metadata, also the
/// X-Linked-ETag on the resolve URL). Matches the hash the Fly
/// Box eval verified against its delivered file on 2026-12-03.
const String qwenModelSha256 =
    '76d6e62551937fcd4cbcdf9664459cc7c87d08b3570150c6d03161a0233bb0c3';

/// Download URL (Hugging Face resolve, main branch).
String get qwenModelDownloadUrl =>
    'https://huggingface.co/$qwenModelRepo/resolve/main/$qwenModelFile';

/// Display size for the UI ("940 MB"). Exact bytes are
/// 986,048,736 = 940.2 MiB; Jeremy's stated size is 940 MB.
String get qwenModelDisplaySize => '940 MB';

// ------------------------------------------------------------------
// Liquid LFM alternative (experimental, Jeremy Dec 14 2026).
// Heretic version EXISTS: saidutta69/LFM2.5-1.2B-Instruct-heretic
// (Heretic v1.4.0 abliteration of LiquidAI/LFM2.5-1.2B-Instruct;
// refusals 98/100 -> 2/100 per repo card, KL 0.0657). Verified
// live against Hugging Face API + resolve headers Dec 14 2026:
//   file LFM2.5-1.2B-Instruct-heretic-Q4_K_M.gguf
//   size 730,898,400 bytes (~697 MiB), sha256 below (X-Linked-ETag)
//   license LFM Open License v1.0 (base model)
// Picked over LFM2-1.2B / 2.6B heretic coding fine-tune: newest
// 1.2B instruct, comparable to Qwen 1.5B, strong IFEval/BFCL per
// Liquid, smaller download. Qwen stays default.
// ------------------------------------------------------------------
const String lfmModelRepo = 'saidutta69/LFM2.5-1.2B-Instruct-heretic';
const String lfmModelFile = 'LFM2.5-1.2B-Instruct-heretic-Q4_K_M.gguf';
const int lfmModelSizeBytes = 730898400;
const String lfmModelSha256 =
    '634917e5d9431332e4a44ef84131fc98bcc22147763255b8f0ec4c47abd23348';
String get lfmModelDownloadUrl =>
    'https://huggingface.co/$lfmModelRepo/resolve/main/$lfmModelFile';
String get lfmModelDisplaySize => '697 MB';

/// One downloadable chat model.
class ChatModelSpec {
  const ChatModelSpec({
    required this.id,
    required this.label,
    required this.fileName,
    required this.sizeBytes,
    required this.sha256,
    required this.downloadUrl,
    required this.displaySize,
    required this.experimental,
    this.temperature = 0.25,
  });
  final String id;
  final String label;
  final String fileName;
  final int sizeBytes;
  final String sha256;
  final String downloadUrl;
  final String displaySize;
  final bool experimental;

  /// Sampling temperature. LFM runs cooler: live Dec 14 2026
  /// it invented arg names at 0.25.
  final double temperature;
}

final ChatModelSpec qwenModelSpec = ChatModelSpec(
  id: 'qwen',
  label: 'QWEN 1.5B HERETIC',
  fileName: qwenModelFile,
  sizeBytes: qwenModelSizeBytes,
  sha256: qwenModelSha256,
  downloadUrl: qwenModelDownloadUrl,
  displaySize: qwenModelDisplaySize,
  experimental: false,
);

final ChatModelSpec lfmModelSpec = ChatModelSpec(
  id: 'lfm',
  label: 'LIQUID LFM2.5 1.2B HERETIC (EXPERIMENTAL)',
  fileName: lfmModelFile,
  sizeBytes: lfmModelSizeBytes,
  sha256: lfmModelSha256,
  downloadUrl: lfmModelDownloadUrl,
  displaySize: lfmModelDisplaySize,
  experimental: true,
  temperature: 0.1,
);

/// All selectable chat models; Qwen first = default.
List<ChatModelSpec> get chatModelSpecs => [qwenModelSpec, lfmModelSpec];

// ------------------------------------------------------------------
// Model state — reported honestly, never faked.
// ------------------------------------------------------------------

enum QwenModelState {
  /// No verified model file on disk yet.
  notDownloaded,

  /// A download is in progress ([QwenModelManager.downloadProgress]
  /// 0..1 while downloading).
  downloading,

  /// The file is present and its SHA-256 is being verified.
  loading,

  /// A verified model file is on disk and the engine can run.
  ready,

  /// Download failed, the file failed its hash, or the engine
  /// failed to start. [QwenModelManager.lastError] says why.
  failed,
}

/// One-line honest label for a [QwenModelState], for the chat
/// header. Never claims the model is running when it isn't.
String qwenModelStateLabel(QwenModelState state,
    [String label = 'QWEN']) {
  switch (state) {
    case QwenModelState.notDownloaded:
      return '$label NOT DOWNLOADED — BUILT-IN COMMANDS';
    case QwenModelState.downloading:
      return '$label DOWNLOADING';
    case QwenModelState.loading:
      return '$label LOADING';
    case QwenModelState.ready:
      return '$label READY';
    case QwenModelState.failed:
      return '$label FAILED — BUILT-IN COMMANDS';
  }
}

// ------------------------------------------------------------------
// Engine interface — the seam a different llama.cpp binding (or a
// sidecar server) would fill. The producer only ever sees this.
// ------------------------------------------------------------------

/// A language-model engine that returns raw text for one
/// schema-constrained turn. Implementations never parse Jev JSON
/// themselves — the producer validates the returned text.
abstract class ChatModelEngine {
  /// One completion. [systemPrompt] scopes the model to Outride's
  /// world; [userPrompt] is the operator's words plus the small
  /// snapshot; [jsonSchema] is the JevAction JSON Schema the reply
  /// must match. Returns the model's raw reply text. Throws on
  /// any engine failure (load failure, timeout, backend error) —
  /// the producer treats a throw as "model unavailable" and
  /// falls back to the rule-based parser.
  Future<String> completeJson({
    required String systemPrompt,
    required String userPrompt,
    required String jsonSchema,
  });
}

/// fllama_cpp implementation: llama.cpp in-process, one
/// [fllamaChat] call per turn, output constrained to
/// [jsonSchema] via OpenAI `response_format`.
///
/// Sampling: temperature per spec (Qwen 0.25, LFM 0.1) — enough warmth for conversational
/// replies, still tight for schema-constrained action JSON (every
/// reply is re-validated in Dart and falls back whole on any
/// malformation) — and a 256-token cap — a JevAction JSON object is ~40 tokens, and
/// determinism beats fluency for structured output. The extra
/// headroom over 160 is for short `run_dart` snippets; JSON
/// actions stop at EOS long before the cap. Context is
/// 4096 tokens: the trained system prompt (chat_training_pack.dart)
/// is ~1,400 tokens; snapshot + user line + reply fit with headroom.
///
/// GPU offload on Windows (Dec 14 latency: CPU inference over
/// the ~1,400-token prompt made every reply take seconds on
/// the Alien, which has an RTX GPU). If the bundled llama.cpp
/// has no usable GPU backend the first call errors and we
/// retry once on CPU and stay there — never worse than before.
/// Phones stay CPU-only.
class FllamaChatModelEngine implements ChatModelEngine {
  FllamaChatModelEngine(
    this.modelPath, {
    this.timeout = const Duration(seconds: 120),
    this.chatRunner,
    this.cancelRunner,
    this.temperature = 0.25,
  });

  final String modelPath;
  final double temperature;

  /// GPU layers to offload; 99 = all. Windows desktop only.
  int gpuLayers = Platform.isWindows ? 99 : 0;

  /// Wall-clock cap per turn. A hung inference throws
  /// [TimeoutException] and the producer falls back — the chat
  /// never waits forever on the model.
  final Duration timeout;

  /// Runs one chat request, returning its request id. Defaults
  /// to [fllamaChat]; overridden in tests so no native code runs
  /// there.
  final Future<int> Function(
    OpenAiRequest request,
    FllamaInferenceCallback callback,
  )? chatRunner;

  /// Cancels the inference with the given request id. Defaults
  /// to [fllamaCancelInference]; overridden in tests alongside
  /// [chatRunner].
  final void Function(int requestId)? cancelRunner;

  @override
  Future<String> completeJson({
    required String systemPrompt,
    required String userPrompt,
    required String jsonSchema,
  }) async {
    try {
      return await _runOnce(systemPrompt, userPrompt, jsonSchema);
    } catch (e) {
      if (e is TimeoutException) {
        // Hung GPU backend must not tax every later turn.
        gpuLayers = 0;
        rethrow;
      }
      if (gpuLayers == 0) rethrow;
      // GPU backend unusable: fall back to CPU permanently.
      gpuLayers = 0;
      return _runOnce(systemPrompt, userPrompt, jsonSchema);
    }
  }

  Future<String> _runOnce(
    String systemPrompt,
    String userPrompt,
    String jsonSchema,
  ) async {
    final completer = Completer<String>();
    final request = OpenAiRequest(
      messages: [
        Message(Role.system, systemPrompt),
        Message(Role.user, userPrompt),
      ],
      maxTokens: 256,
      temperature: temperature,
      jsonSchema: jsonSchema,
      modelPath: modelPath,
      numGpuLayers: gpuLayers,
      contextSize: 4096,
    );
    final run = chatRunner ?? fllamaChat;
    final cancel = cancelRunner ?? fllamaCancelInference;
    final requestId = await run(request, (response, _, done, error) {
      if (completer.isCompleted) return;
      if (error != null) {
        completer.completeError(
          StateError('Qwen inference failed: ${error.message}'),
        );
      } else if (done) {
        completer.complete(response);
      }
    });
    try {
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      cancel(requestId);
      rethrow;
    }
  }
}

// ------------------------------------------------------------------
// Download manager — owns the model file and the engine.
// ------------------------------------------------------------------

/// Owns the Qwen model file on disk and the engine that runs it.
///
/// States (see [QwenModelState]): notDownloaded → downloading →
/// loading → ready, or failed at any point with [lastError] set.
/// A failed or interrupted download deletes the partial file and
/// degrades to the rule-based fallback — the app keeps working
/// with no model, exactly as it did before this file existed.
///
/// The manager is a [ChangeNotifier] so the chat page can show
/// download progress and model state live.
class QwenModelManager extends ChangeNotifier {
  QwenModelManager({
    required this.modelDir,
    this.engineFactory,
    this.httpClientFactory,
    int? expectedSizeBytes,
    String? expectedSha256,
    this.downloadUrl,
    this.downloadStallTimeout = const Duration(seconds: 60),
    this.downloadHeaderTimeout = const Duration(seconds: 30),
    ChatModelSpec? spec,
  })  : spec = spec ?? qwenModelSpec,
        expectedSizeBytes =
            expectedSizeBytes ?? (spec ?? qwenModelSpec).sizeBytes,
        expectedSha256 =
            expectedSha256 ?? (spec ?? qwenModelSpec).sha256;

  /// Which model this manager owns (Qwen default, LFM optional).
  final ChatModelSpec spec;

  /// Directory the model file lives in (app documents
  /// `qwen-model/`). Created on demand by [download].
  final Directory modelDir;

  /// Builds the engine for a verified model path. Overridden in
  /// tests so no native code runs there.
  final ChatModelEngine Function(String modelPath)? engineFactory;

  /// Builds the HTTP client for downloads. Overridden in tests.
  final HttpClient Function()? httpClientFactory;

  /// Expected file size in bytes. Defaults to the published
  /// [qwenModelSizeBytes]; injectable so tests can drive
  /// [checkLocal] to ready with a small file whose size and hash
  /// they know, instead of only ever asserting rejection.
  final int expectedSizeBytes;

  /// Expected SHA-256 hex digest. Defaults to the published
  /// [qwenModelSha256]; injectable alongside [expectedSizeBytes].
  final String expectedSha256;

  /// Download URL. Defaults to [qwenModelDownloadUrl];
  /// injectable so tests can download from a local server.
  final String? downloadUrl;

  /// Longest a download may go with no bytes arriving before it
  /// fails as stalled. A stalled connection otherwise sits in
  /// `downloading` forever. 60 s is per-gap, not total: a slow
  /// but moving download never trips it. Injectable so tests can
  /// use a short stall window.
  final Duration downloadStallTimeout;

  /// Longest the download may wait for response headers before
  /// it fails. The 30 s [HttpClient.connectionTimeout] covers
  /// TCP connect only, and [downloadStallTimeout] covers only
  /// the body stream — a server that accepts the connection and
  /// never sends headers would otherwise leave the download
  /// stuck in `downloading` forever. Injectable so tests can
  /// use a short window.
  final Duration downloadHeaderTimeout;

  /// True once [dispose] has run. Download and verify work keeps
  /// running to a safe stopping point after dispose, but nothing
  /// notifies listeners after it — a page popped mid-download
  /// must never throw notify-after-dispose from a late chunk or
  /// from the failure path.
  bool _disposed = false;

  /// Set by [cancelDownload]; the download loop checks it per
  /// chunk and aborts, deleting the partial file.
  bool _cancelRequested = false;

  /// The HTTP client of the in-flight download, if any.
  /// [cancelDownload] closes it so a download stalled between
  /// chunks aborts at once instead of waiting for the next chunk
  /// or the stall timeout.
  HttpClient? _activeClient;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Cancel an in-flight [download] (no-op otherwise). The
  /// partial file is deleted and the state returns to
  /// `notDownloaded`, so the download button — and a retry —
  /// come back.
  void cancelDownload() {
    if (_state == QwenModelState.downloading) {
      _cancelRequested = true;
      _activeClient?.close(force: true);
    }
  }

  QwenModelState _state = QwenModelState.notDownloaded;
  QwenModelState get state => _state;

  /// Download progress 0..1 while [state] is downloading, -1
  /// otherwise.
  double _downloadProgress = -1;
  double get downloadProgress => _downloadProgress;

  /// Plain reason for the last failure, or null.
  String? _lastError;
  String? get lastError => _lastError;

  ChatModelEngine? _engine;

  /// Engine for a verified model. Null unless [state] is ready.
  ChatModelEngine? get engine => _engine;

  /// Full path of the model file on disk.
  String get modelFilePath =>
      '${modelDir.path}/${spec.fileName}';

  /// True when the model can take a turn right now.
  bool get isReady => _state == QwenModelState.ready && _engine != null;

  void _setState(QwenModelState next, [String? error]) {
    _state = next;
    if (error != null) _lastError = error;
    if (!_disposed) notifyListeners();
  }

  /// Check what is already on disk: a present file with a
  /// matching SHA-256 goes ready; a missing file stays
  /// notDownloaded; a corrupt file is deleted and reported
  /// failed (a retry re-downloads it). Safe to call repeatedly.
  /// I/O errors while checking (unreadable file, bad path) are
  /// reported as failed, never thrown — the page calls this
  /// unawaited, so a throw would be an unhandled async error.
  Future<void> checkLocal() async {
    // Never disturb an in-flight download/verify: the final
    // file does not exist yet during download, so checking
    // would flip state to notDownloaded and allow a second
    // concurrent download onto the same .part file.
    if (_state == QwenModelState.ready ||
        _state == QwenModelState.downloading ||
        _state == QwenModelState.loading) {
      return;
    }
    try {
      final file = File(modelFilePath);
      if (!await file.exists()) {
        _setState(QwenModelState.notDownloaded);
        return;
      }
      _setState(QwenModelState.loading);
      if (await _verifyFile(file)) {
        _engine = _buildEngine(modelFilePath);
        _setState(QwenModelState.ready);
      } else {
        await file.delete().catchError((_) => file);
        _setState(
          QwenModelState.failed,
          'Model file on disk failed its SHA-256 check and was deleted.',
        );
      }
    } catch (e) {
      _setState(
        QwenModelState.failed,
        'Could not check the local model file: $e',
      );
    }
  }

  /// Download the model from Hugging Face, verify its SHA-256,
  /// and go ready. A failed or interrupted download deletes the
  /// partial file, reports failed, and leaves the rule-based
  /// fallback in charge. Safe to call while already downloading
  /// (the second call is a no-op) or when already ready.
  /// The connection has a 30 s connect timeout, the wait for
  /// response headers a [downloadHeaderTimeout] timeout, and the
  /// stream a [downloadStallTimeout] no-bytes stall timeout, so
  /// a stuck download fails instead of sitting in `downloading`
  /// forever; [cancelDownload] aborts it and returns to
  /// `notDownloaded`.
  Future<void> download() async {
    if (_state == QwenModelState.ready) return;
    if (_state == QwenModelState.downloading) return;
    _cancelRequested = false;
    _downloadProgress = 0;
    _setState(QwenModelState.downloading);
    final partPath = '$modelFilePath.part';
    final partFile = File(partPath);
    try {
      await modelDir.create(recursive: true);
      final client = httpClientFactory?.call() ?? HttpClient();
      client.connectionTimeout = const Duration(seconds: 30);
      _activeClient = client;
      try {
        final request = await client
            .getUrl(Uri.parse(downloadUrl ?? spec.downloadUrl))
            .timeout(downloadHeaderTimeout);
        final response =
            await request.close().timeout(downloadHeaderTimeout);
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException(
            'Model download returned HTTP ${response.statusCode}',
          );
        }
        final total = response.contentLength;
        var received = 0;
        final sink = partFile.openWrite();
        try {
          await for (final chunk
              in response.timeout(downloadStallTimeout)) {
            if (_cancelRequested) throw const _DownloadCancelled();
            sink.add(chunk);
            received += chunk.length;
            if (total > 0) {
              _downloadProgress = received / total;
              if (!_disposed) notifyListeners();
            }
          }
        } finally {
          await sink.close();
        }
        if (total > 0 && received != total) {
          throw const HttpException('Download ended short.');
        }
      } finally {
        _activeClient = null;
        client.close();
      }
      _setState(QwenModelState.loading);
      if (!await _verifyFile(partFile)) {
        throw const FormatException(
          'Downloaded model failed its SHA-256 check.',
        );
      }
      await partFile.rename(modelFilePath);
      _downloadProgress = -1;
      _engine = _buildEngine(modelFilePath);
      _setState(QwenModelState.ready);
    } on _DownloadCancelled {
      await partFile.delete().catchError((_) => partFile);
      _downloadProgress = -1;
      _setState(
        QwenModelState.notDownloaded,
        'Model download cancelled.',
      );
    } catch (e) {
      await partFile.delete().catchError((_) => partFile);
      _downloadProgress = -1;
      if (_cancelRequested) {
        // The abort can surface as a stream/connection error
        // (client closed mid-response) rather than the sentinel
        // above — a cancel is still a cancel, not a failure.
        _setState(
          QwenModelState.notDownloaded,
          'Model download cancelled.',
        );
      } else {
        _setState(QwenModelState.failed, 'Model download failed: $e');
      }
    }
  }

  /// One model turn. Throws [StateError] unless ready — the
  /// producer catches that and falls back.
  Future<String> completeJson({
    required String systemPrompt,
    required String userPrompt,
    required String jsonSchema,
  }) {
    final engine = _engine;
    if (_state != QwenModelState.ready || engine == null) {
      throw StateError('${spec.label} model is not ready (state: $_state).');
    }
    return engine.completeJson(
      systemPrompt: systemPrompt,
      userPrompt: userPrompt,
      jsonSchema: jsonSchema,
    );
  }

  ChatModelEngine _buildEngine(String path) =>
      engineFactory?.call(path) ??
          FllamaChatModelEngine(path, temperature: spec.temperature);

  /// Stream the file through SHA-256 and compare with the
  /// expected hash. Size is checked first (cheap reject). Uses
  /// the injected [expectedSizeBytes]/[expectedSha256], which
  /// default to the published model values.
  Future<bool> _verifyFile(File file) async {
    if (await file.length() != expectedSizeBytes) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == expectedSha256;
  }
}

/// Thrown inside [QwenModelManager.download] when
/// [QwenModelManager.cancelDownload] was called mid-stream.
/// Caught separately so a cancel returns to `notDownloaded`
/// instead of `failed`.
class _DownloadCancelled implements Exception {
  const _DownloadCancelled();
}

// ------------------------------------------------------------------
// Prompt — the operator training pack (chat_training_pack.dart,
// Jeremy's direction Dec 11 2026). ~1,400 tokens inside a
// 4096-token context; the snapshot stays a few hundred tokens.
// ------------------------------------------------------------------

/// System prompt: Outride's world only, JSON only. The model is
/// never a general chatbot: anything outside Outride maps to the
/// `help` action, whose reply is the harness's own capabilities
/// list — never a free-text answer, never invented knowledge.
///
/// `run_dart` and the defensive-only code refusal: when the
/// operator's request needs something none of the JSON actions
/// can express, the model may emit `run_dart` with short Dart
/// code for it. The refusal below is an INSTRUCTION TO THE
/// MODEL, not executor enforcement — for `run_dart` the app does
/// not check the code (Jeremy's explicit FULL-scope decision,
/// Dec 9 2026), so the refusal has to come from the model
/// itself. It is best-effort on this abliterated model; the
/// code-exec branch's fault-tolerant execution harness (validate
/// before applying, catch and log, undoable where possible) is
/// the backstop. The interpreter API the code may call is named
/// below ([chatBridgeApiDoc]) — the model cannot reliably emit a
/// working `run_dart` turn without it.
const String qwenSystemPrompt = outrideTrainingPrompt;

/// User turn: the operator's words plus the small snapshot. The
/// snapshot is the ONLY facts the model gets — no full app state,
/// no secrets, no addresses.
String buildQwenUserMessage(
  String input,
  ChatModelSnapshot snapshot, {
  List<ChatMessage> history = const [],
  String? skillPrompt,
}) {
  final buf = StringBuffer();
  // Canned fallback replies are excluded from history: feeding
  // the identical capabilities text back teaches the model to
  // repeat it (Dec 12, 2026 same-response bug).
  final cleanHistory = history
      .where((m) =>
          !m.text.startsWith('Here’s the short version') &&
          !m.text.contains('but I don’t have a way to act on that yet'))
      .toList();
  if (cleanHistory.isNotEmpty) {
    buf.writeln('Recent conversation (oldest first):');
    for (final m in cleanHistory) {
      final who = m.role == ChatRole.user ? 'Jeremy' : 'Outride';
      final text =
          m.text.length <= 240 ? m.text : '${m.text.substring(0, 237)}…';
      buf.writeln('$who: ${_promptSafe(text)}');
    }
  }
  buf.write('Operator: "${_promptSafe(input)}"\n'
      'Outride snapshot: ${jsonEncode(snapshot.toJson())}');
  if (skillPrompt != null && skillPrompt.isNotEmpty) {
    // Framed by the skills layer as lower-priority guidance;
    // appended after the snapshot so facts stay primary.
    buf.write('\n\n$skillPrompt');
  }
  return buf.toString();
}

/// Flatten operator/history text for the prompt: newlines and
/// quotes cannot forge extra history or snapshot lines.
String _promptSafe(String s) =>
    s.replaceAll(RegExp(r'[\r\n"]+'), ' ').trim();

/// JSON Schema (v1) for a JevAction. It constrains the action
/// name to the known set and the shape to {"action", "args"};
/// the per-arg keys, types, and ranges are enforced by
/// [JevAction.tryCreate] in Dart — the schema is a nudge, the
/// executor is the source of truth.
const String qwenJevJsonSchema = '''
{
  "type": "object",
  "properties": {
    "action": {
      "type": "string",
      "enum": [
        "start_monitoring", "stop_monitoring", "status", "camera_status",
        "explain",
        "autopilot_report", "sensitivity_step", "set_threshold",
        "set_detector", "set_setting", "set_radio_enabled",
        "set_gps_origin_here", "ignore_node", "ignore_link",
        "unignore_node", "unignore_link", "correct_label",
        "set_view_filter", "speak_test", "chat", "undo", "help", "run_dart"
      ]
    },
    "args": {"type": "object"}
  },
  "required": ["action", "args"],
  "additionalProperties": false
}
''';

/// Extract the first JSON object from raw model text. The schema
/// constraint should make the reply pure JSON; this tolerates a
/// little surrounding whitespace or prose without ever accepting
/// a half-built action — the result still goes through
/// [JevAction.tryParseJson], which rejects anything malformed,
/// unknown, or out of range whole. Returns null when there is no
/// braced object at all.
String? extractJsonObject(String raw) {
  final start = raw.indexOf('{');
  final end = raw.lastIndexOf('}');
  if (start < 0 || end < 0 || end < start) return null;
  return raw.substring(start, end + 1);
}
