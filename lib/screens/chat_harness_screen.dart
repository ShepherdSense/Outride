/// Chat harness page — the dedicated home for the voice/chat
/// experience.
///
/// Hosted in the AI nav section (phone icon, between Home and
/// Sensors) with typed chat and the voice call together; also
/// pushable as its own page. The conversation lives here: message list,
/// text input + mic, undo, speaker toggle, and the live status
/// line. The page owns the controller, the autopilot, voice input,
/// and spoken replies; the harness core owns the decisions.
///
/// Glow: the header carries the harness glow ([ChatGlowContainer])
/// in one of three states — idle (steady soft amber), listening
/// (brighter, breathing — the mic is live), working (tighter halo,
/// slow pulse — executing a change). The mic button glows with the
/// same states. The glow is a status light: at a glance it says
/// what the harness is doing.
///
/// Autopilot wiring: the page builds the [MachineProfile] from the
/// app's own phone tier, evaluates the autopilot on a timer, and
/// refreshes the header status line on the autopilot's own
/// (hidden, AI-managed) cadence — the hidden settings are real
/// timers here, not decoration.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/chat_autopilot.dart';
import '../services/chat_code_exec.dart';
import '../services/chat_decider.dart';
import '../services/chat_harness.dart';
import '../services/chat_harness_app.dart';
import '../services/chat_harness_store.dart';
import '../services/chat_qwen_model.dart';
import '../services/chat_skill_handlers.dart';
import '../services/chat_skills_store.dart';
import 'chat_skills_screen.dart';
import '../services/chat_speech.dart';
import '../services/chat_vision.dart';
import '../services/chat_voice_call.dart';
import '../services/chat_voice_input.dart';
import '../services/chat_voices.dart';
import '../services/chat_voices_kokoro.dart';
import '../services/chat_voices_supertonic.dart';
import '../services/universal_camera_hub.dart';
import '../services/phone_tier.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../widgets/chat_harness_glow.dart';

class ChatHarnessPage extends StatefulWidget {
  const ChatHarnessPage({
    super.key,
    required this.state,
    this.controller,
    this.voiceInput,
    this.speech,
    this.autopilot,
    this.voiceManager,
    this.embedded = false,
    this.autoStartCall = false,
  });

  final AppState state;

  /// Test seams: production passes none of these and the page
  /// builds the real controller / voice / autopilot itself.
  final ChatHarnessController? controller;
  final ChatVoiceInput? voiceInput;
  final ChatSpeech? speech;
  final ChatAutopilot? autopilot;

  /// Voice manager (Kokoro when its model is installed, else
  /// system TTS). When null the page builds one; spoken replies
  /// then follow the selected voice profile.
  final ChatVoiceManager? voiceManager;

  /// True when hosted in the AI nav section (between Home and
  /// Sensors): no own AppBar (the shell provides it), typed chat
  /// and voice call together in one place.
  final bool embedded;

  /// Start the voice call as soon as the page is ready (the AI
  /// section is the call entry point).
  final bool autoStartCall;

  @override
  State<ChatHarnessPage> createState() => _ChatHarnessPageState();
}

class _ChatHarnessPageState extends State<ChatHarnessPage> {
  late final ChatHarnessController _controller;
  late final ChatAutopilot _autopilot;
  late final ChatVoiceInput _voiceInput;
  late final ChatSpeech _speech;
  late final ChatVoiceManager _voiceManager;

  /// Qwen model manager (download-on-first-run, SHA-256
  /// verified). Null until the controller is built; the page
  /// owns it and shows its state in the header line. The chat
  /// works fully on built-in commands while the model is absent.
  QwenModelManager? _qwenManager;
  final Map<String, QwenModelManager> _modelManagers = {};
  String _selectedModelId = 'qwen';
  QwenModelManager? get _activeManager =>
      _modelManagers[_selectedModelId] ?? _qwenManager;

  /// Kokoro engine the default voice manager uses, held so the
  /// download button can provision the model on demand (see
  /// [_kokoroDownloadButton]). Null when a voice manager was
  /// injected (tests) — then there is no engine to download
  /// with and the button stays hidden.
  KokoroVoiceEngine? _kokoroEngine;

  /// Kokoro model download in flight (screen state only — the
  /// engine/store owns the actual download and its cancel).
  bool _kokoroDownloading = false;
  double? _kokoroDownloadProgress;

  /// Vision layer (Dec 9, 2026). Null until the controller is
  /// built; the page owns it. The OAK-D Pro bridge feed is the
  /// live detector path — detections only, person-filtered at
  /// ingest, corroboration-only, never the tripwire.
  VisionService? _vision;
  bool _ownsController = false;
  bool _controllerBuilt = false;
  bool _ready = false;
  bool _speakerOn = true;
  // Reference-counted playback: overlapping replies queue in
  // ChatSpeech, and the VAD must stay ducked until the LAST
  // queued reply finishes — a bare bool un-ducked mid-playback
  // and the app transcribed its own voice.
  final List<String> _spokenQueue = [];
  bool get _speaking => _spokenQueue.isNotEmpty;
  bool _callStarting = false;
  int _callGeneration = 0;
  VoiceCallSession? _call;
  VoiceCallState _callState = VoiceCallState.idle;
  bool get _inCall => _call?.active ?? false;
  final FocusNode _composerFocus = FocusNode();
  int _lastSpokenIndex = -1;
  int _lastMessageCount = 0;

  final TextEditingController _composer = TextEditingController();
  final ScrollController _scroll = ScrollController();
  Timer? _autopilotTimer;
  Timer? _statusTimer;
  Timer? _rescanTimer;
  FileChatHarnessStore? _fileStore;

  /// Jev decider shadow trial (experimental, default OFF):
  /// log-only, never actuates. Hub URL comes from the build-time
  /// OUTRIDE_JEV_HUB_URL define (empty = no hub = rules only);
  /// on mobile this is at most a LAN client to the Windows hub —
  /// no model is bundled or loaded on the phone.
  bool _jevShadowEnabled = false;
  String? _jevShadowLast;
  static const String _jevHubUrl =
      String.fromEnvironment('OUTRIDE_JEV_HUB_URL');

  /// True only when a decider client can actually exist on this
  /// platform with the configured hub URL (LAN/loopback rules +
  /// platform split). The header text and switch follow this —
  /// never claim ON when the producer is rules-only.
  bool get _jevHubUsable => jevDeciderUsableOnPlatform(
        JevDeciderConfig(
          shadowEnabled: true,
          hubUrl: _jevHubUrl.isEmpty ? null : _jevHubUrl,
        ),
        defaultTargetPlatform,
        isWeb: kIsWeb,
      );

  /// Skills layer (Dec 11, 2026): engine + pack store, built
  /// with the controller. Null when a controller was injected
  /// (tests) — the SKILLS button then stays hidden.
  SkillEngine? _skillEngine;
  SkillsStore? _skillsStore;

  AppState get _state => widget.state;

  @override
  void initState() {
    super.initState();
    _voiceInput = widget.voiceInput ?? defaultChatVoiceInput();
    // Voice profiles: the manager owns the picker + the engine
    // rule (Kokoro when its model is installed, else system TTS).
    // Spoken replies go through it via ChatVoiceSynthesizer, so
    // they follow the selected profile. The manager probes Kokoro
    // asynchronously; until then the header shows System TTS.
    // The Kokoro engine is wired here (its model is downloaded
    // on first run — see docs/voices.md — and the download
    // button below provisions it on demand): when the model is
    // missing the probe fails and the manager speaks through
    // system TTS and says so in the header, never silently.
    if (widget.voiceManager == null) {
      _kokoroEngine = KokoroVoiceEngine();
    }
    _voiceManager = widget.voiceManager ??
        ChatVoiceManager(
          supertonicEngine: SupertonicVoiceEngine(),
          kokoroEngine: _kokoroEngine!,
        );
    unawaited(_voiceManager.init().then((_) {
      if (mounted) setState(() {});
    }));
    _speech = widget.speech ??
        ChatSpeech(
          synthesizer: ChatVoiceSynthesizer(_voiceManager),
          onFirstSpeak: () => _autopilot.reportVoice(speakerProven: true),
        );
    _autopilot = widget.autopilot ??
        ChatAutopilot(
          profile: MachineProfile.detect(
            phoneTierActive: _state.phoneTier.active,
            unavailableSources: _state.phoneTier.unavailableSources
                .map((s) => s.label)
                .toList(),
          ),
        );
    final controller = widget.controller;
    if (controller != null) {
      _controller = controller;
      _controllerBuilt = true;
      _finishInit();
    } else {
      _ownsController = true;
      unawaited(_buildController());
    }
  }

  Future<void> _buildController() async {
    final store = await FileChatHarnessStore.load();
    if (!mounted) return;
    _fileStore = store;
    _jevShadowEnabled = await store.loadJevShadowEnabled();
    if (!mounted) return;
    _autopilot.store = store;
    // Deterministic engine (Dec 14 2026, Jeremy: scratch the
    // loaded-LLM implementation — too much memory, doesn't
    // work well). No Qwen/LFM manager is created, nothing is
    // downloaded or loaded; the rule/Jev engine below is the
    // brain. Model code stays in git history/repo, inactive.
    // Vision layer (Dec 9, 2026): the OAK-D Pro bridge feed is
    // the live detector path tonight — the model runs on the
    // camera's Myriad X VPU and only detections cross the wire
    // (UDP 49160, shared hub — the feed never binds the port
    // itself). The service is person-filtered at ingest and
    // corroboration-only: vision never touches the tripwire.
    // UVC auto-connect runs beside it: any USB camera plugged
    // in connects automatically (motion-only until a class
    // detector lands; the OAK bridge is the class detector).
    // Shared hub: AI tab and Sensors -> Camera use the SAME
    // auto-connected cameras (no double-open fight).
    final vision = UniversalCameraHub.acquire();
    UniversalCameraHub.addListener(_onCameraHubChanged);
    _vision = vision;
    // Skills: built-ins + installed user packs in one routing
    // index, manual chunks from the bundled asset, operator
    // memory from disk. A failure anywhere here degrades to
    // built-ins only — never blocks the chat.
    final skillsStore = SkillsStore(store.dir);
    _skillsStore = skillsStore;
    final skillPacks = builtinSkillPacks();
    try {
      final disabled = await skillsStore.loadDisabledBuiltins();
      for (final pack in skillPacks) {
        if (disabled.contains(pack.name)) pack.enabled = false;
      }
      final installed = await skillsStore.loadInstalled();
      skillPacks.addAll(installed.packs);
    } catch (_) {}
    ManualIndex manualIndex;
    try {
      final raw = await rootBundle.loadString('assets/manual_chunks.json');
      manualIndex = ManualIndex(parseManualChunks(raw));
    } catch (_) {
      manualIndex = ManualIndex(const []);
    }
    OperatorMemory memory;
    try {
      memory = await skillsStore.loadMemory();
    } catch (_) {
      memory = OperatorMemory();
    }
    if (!mounted) return;
    final skillEngine = SkillEngine(
      packs: skillPacks,
      manualIndex: manualIndex,
      memory: memory,
      onMemoryChanged: skillsStore.saveMemory,
      onSkillEvent: (pack, event) {
        unawaited(skillsStore.appendSkillEvent(pack, event));
      },
      onSkillAction: (pack, action) {
        unawaited(skillsStore.appendSkillAction(pack, action));
        if (!pack.firstParty) {
          unawaited(skillsStore.touchLastUsed(pack.name, DateTime.now()));
        }
      },
    );
    _skillEngine = skillEngine;
    _controller = ChatHarnessController(
      skillEngine: skillEngine,
      surface: AppStateChatSurface(_state, vision: vision),
      classifier: AppStateClassifierSource(_state),
      store: store,
      autopilotReport: () async => _autopilot.recentReport(),
      producer: buildDeciderChatProducer(
        inner: const RuleBasedChatProducer(),
        // Wrapper construction allowed; the live toggle below
        // (enabled:) is the actual gate, default OFF.
        config: JevDeciderConfig(
          shadowEnabled: true,
          hubUrl: _jevHubUrl.isEmpty ? null : _jevHubUrl,
        ),
        enabled: () => _jevShadowEnabled,
        onShadow: (entry) {
          unawaited(store.appendJevShadowEntry(entry));
          if (mounted) {
            setState(() => _jevShadowLast =
                'shadow: ${entry.verdict}'
                '${entry.choice == null ? '' : ' · ${entry.choice}'}'
                '${entry.margin == null ? '' : ' · margin ${entry.margin!.toStringAsFixed(2)}'}'
                ' · never actuates');
          }
        },
      ),
      onChatDrivenChange: _evaluateAutopilot,
      vision: vision,
      // `run_dart` interpreter, logging every snippet run to
      // chat_code_exec_log.jsonl beside the harness store files.
      codeExecutor: DartEvalChatCodeExecutor(
        logSink: FileChatCodeExecLog(store.dir).append,
      ),
    );
    _controllerBuilt = true;
    _finishInit();
  }

  void _finishInit() {
    // A chat-driven change re-evaluates the autopilot (its doc
    // promises "after any chat-driven change", not just the timer).
    _controller.onChatDrivenChange = _evaluateAutopilot;
    unawaited(_controller.init().then((_) {
      if (!mounted) return;
      setState(() => _ready = true);
      _evaluateAutopilot();
      if (widget.autoStartCall) unawaited(_startCall());
    }));
    _autopilotTimer = Timer.periodic(
        const Duration(seconds: 30), (_) => _evaluateAutopilot());
    _rescheduleStatusTimer();
    _rescheduleRescanTimer();
  }

  void _evaluateAutopilot() {
    if (!mounted) return;
    _autopilot.evaluate(
      polling: _state.polling,
      disturbedLinks: _state.disturbedLinks.length,
      driverCount: _state.driverStatuses.length,
    );
    _rescheduleStatusTimer();
    _rescheduleRescanTimer();
    // Wire the autopilot's own settings into their consumers:
    // status batch into the controller's status reply, the audit
    // cap into the file store, the retry backoff into speech.
    if (_controllerBuilt) {
      _controller.statusBatchSize = _autopilot.settings.statusBatchSize;
    }
    _fileStore?.autopilotLogMaxEntries =
        _autopilot.settings.auditLogMaxEntries;
    _speech.retryBackoff =
        Duration(seconds: _autopilot.settings.retryBackoffSecs.round());
    if (mounted) setState(() {});
  }

  void _rescheduleStatusTimer() {
    _statusTimer?.cancel();
    final interval = _autopilot.settings.effectiveChatPollIntervalSecs;
    _statusTimer = Timer.periodic(
      Duration(milliseconds: (interval * 1000).round()),
      (_) {
        if (!mounted) return;
        // Pick up a freshly provisioned voice model without a
        // restart; refresh() is a no-op once Supertonic is up.
        unawaited(_voiceManager.refresh());
        setState(() {});
      },
    );
  }

  /// The integration-rescan timer: on the autopilot's own
  /// discoveryRescanSecs cadence the inventory is re-read (the
  /// controller snapshot and this page's live line are assembled
  /// fresh from AppState on every evaluate), so a plugged-in
  /// radio is picked up with no manual enabling step.
  void _rescheduleRescanTimer() {
    _rescanTimer?.cancel();
    final secs = _autopilot.settings.discoveryRescanSecs;
    _rescanTimer = Timer.periodic(
      Duration(milliseconds: (secs * 1000).round()),
      (_) => _evaluateAutopilot(),
    );
  }

  void _onCameraHubChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _autopilotTimer?.cancel();
    _statusTimer?.cancel();
    _rescanTimer?.cancel();
    for (final mgr in _modelManagers.values.toSet()) {
      mgr.cancelDownload();
      mgr.dispose();
    }
    if (_modelManagers.isEmpty) _qwenManager?.dispose();
    if (_vision != null) {
      _vision = null;
      UniversalCameraHub.removeListener(_onCameraHubChanged);
      UniversalCameraHub.release();
    }
    _callGeneration++;
    _callStarting = false;
    unawaited(_call?.stop() ?? Future.value());
    _call = null;
    _composerFocus.dispose();
    unawaited(_voiceInput.stop());
    unawaited(_speech.stop());
    unawaited(_voiceManager.stop());
    _composer.dispose();
    _scroll.dispose();
    if (_ownsController && _controllerBuilt) _controller.dispose();
    super.dispose();
  }

  ChatGlowState get _glow {
    if (_inCall) return ChatGlowState.listening;
    if (_controller.working) return ChatGlowState.working;
    return ChatGlowState.idle;
  }

  String get _glowWord => switch (_glow) {
        ChatGlowState.idle => 'IDLE',
        ChatGlowState.listening => 'LISTENING',
        ChatGlowState.working => 'WORKING',
      };

  String _liveLine() {
    final disturbed = _state.disturbedLinks.length;
    final qwen = _activeManager;
    // Refreshed by the status timer (~1 s), so download
    // progress and model state stay live without a listener.
    final qwenBit = qwen == null
        ? ''
        : ' · ${qwenModelStateLabel(qwen.state, qwen.spec.label)}'
            '${qwen.state == QwenModelState.downloading && qwen.downloadProgress >= 0 ? ' ${(qwen.downloadProgress * 100).round()}%' : ''}';
    return '${_state.polling ? 'MONITORING' : 'PAUSED'}'
        '${_state.settings.simulatedMode ? ' · SIM' : ' · LIVE'}'
        '${disturbed > 0 ? ' · $disturbed LINK${disturbed > 1 ? 'S' : ''} DISTURBED' : ''}'
        ' · VOICE ${_voiceManager.selectedProfile.label.toUpperCase()}'
        ' (${_voiceManager.engineLabel.toUpperCase()})'
        '$qwenBit';
  }

  /// Voice picker row under the header: the two profiles
  /// (Roscoe / Roscoe female) plus which engine is actually
  /// speaking. When Kokoro is not installed the row says so
  /// plainly — the picker still works, it just drives the system
  /// TTS engine (see docs/voices.md).
  Widget _modelPickerRow() {
    final active = _activeManager;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      child: Row(children: [
        const Icon(Icons.psychology, size: 14, color: OutrideColors.muted),
        const SizedBox(width: 6),
        Expanded(child: Text(
          'MODEL: ${active?.spec.label ?? 'QWEN'}',
          style: OutrideType.rowValue(OutrideColors.muted).copyWith(fontSize: 11),
        )),
        PopupMenuButton<String>(
          tooltip: 'CHANGE MODEL',
          onOpened: () {
            for (final mgr in _modelManagers.values) {
              unawaited(mgr.checkLocal());
            }
          },
          icon: const Icon(Icons.keyboard_arrow_down, size: 18, color: OutrideColors.accent),
          onSelected: (id) async {
            setState(() => _selectedModelId = id);
            final mgr = _modelManagers[id];
            if (mgr != null) {
              unawaited(mgr.checkLocal());
            }
            try {
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString('chat_model_id', id);
            } catch (_) {}
          },
          itemBuilder: (context) => [
            for (final spec in chatModelSpecs)
              PopupMenuItem<String>(
                value: spec.id,
                child: Text(
                  '${spec.label}${spec.id == _selectedModelId ? ' ✓' : ''}\n'
                  '${spec.displaySize} download — '
                  '${_modelManagers[spec.id] == null ? 'unknown' : qwenModelStateLabel(_modelManagers[spec.id]!.state, spec.label)}',
                  style: const TextStyle(fontSize: 13),
                ),
              ),
          ],
        ),
      ]),
    );
  }

  Widget _voicePickerRow() {
    final manager = _voiceManager;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      child: Row(
        children: [
          const Icon(Icons.record_voice_over,
              size: 14, color: OutrideColors.muted),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              'VOICE: ${manager.selectedProfile.label.toUpperCase()}'
              ' — ${manager.engineLabel.toUpperCase()}'
              '${manager.supertonicAvailable ? '' : manager.supertonicProvisioning ? ' (BETTER VOICE MODEL DOWNLOADING)' : manager.supertonicProvisionFailed ? ' (BETTER VOICE MODEL DOWNLOAD FAILED — FALLBACK SPEAKING)' : ' (BETTER VOICE MODEL NOT INSTALLED)'}',
              style: OutrideType.rowValue(OutrideColors.muted)
                  .copyWith(fontSize: 11),
            ),
          ),
          PopupMenuButton<ChatVoiceProfile>(
            tooltip: 'CHANGE VOICE',
            icon: const Icon(Icons.keyboard_arrow_down,
                size: 18, color: OutrideColors.accent),
            onSelected: (profile) async {
              await manager.selectProfile(profile);
              if (mounted) setState(() {});
            },
            itemBuilder: (context) => [
              for (final profile in manager.profiles)
                PopupMenuItem<ChatVoiceProfile>(
                  value: profile,
                  child: Text(
                    '${profile.label}'
                    '${profile.id == manager.selectedProfile.id ? ' ✓' : ''}\n'
                    '${profile.description}',
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Download affordance for the Qwen model. Shown only while
  /// there is no verified model on disk (not downloaded, or a
  /// failed download). Tapping starts the 986 MB download from
  /// Hugging Face; progress shows in the header line. The chat
  /// keeps working on built-in commands throughout. While a
  /// download is running the button becomes CANCEL, so a stuck
  /// download can be stopped and retried instead of sitting in
  /// `downloading` with no affordance at all.
  Widget? _qwenDownloadButton() {
    final qwen = _activeManager;
    if (qwen == null) return null;
    if (qwen.state == QwenModelState.downloading) {
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () {
            qwen.cancelDownload();
            setState(() {});
          },
          child: Text(
            'CANCEL ${qwen.spec.label} DOWNLOAD',
            style: OutrideType.section(11).copyWith(
              color: OutrideColors.accent,
            ),
          ),
        ),
      );
    }
    if (qwen.state != QwenModelState.notDownloaded &&
        qwen.state != QwenModelState.failed) {
      return null;
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton(
        style: TextButton.styleFrom(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: () {
          unawaited(qwen.download());
          setState(() {});
        },
        child: Text(
          qwen.state == QwenModelState.failed
              ? '${qwen.spec.label} DOWNLOAD FAILED — TAP TO RETRY (${qwen.spec.displaySize})'
              : 'DOWNLOAD ${qwen.spec.label} (${qwen.spec.displaySize})',
          style: OutrideType.section(11).copyWith(
            color: OutrideColors.accent,
          ),
        ),
      ),
    );
  }

  /// Download affordance for the Kokoro voice model. Shown only
  /// while the default engine exists and the model is not
  /// installed (Kokoro unavailable). Tapping starts the ~310 MB
  /// download from the kokoro-onnx releases; progress shows on
  /// the button. While a download is running the button becomes
  /// CANCEL, so a stuck download can be stopped and retried.
  /// After a successful download the voice manager re-probes so
  /// Kokoro starts speaking without a restart. The chat keeps
  /// working on system TTS throughout.
  Widget? _kokoroDownloadButton() {
    final engine = _kokoroEngine;
    if (engine == null) return null;
    if (_voiceManager.kokoroAvailable) return null;
    if (_kokoroDownloading) {
      final pct = _kokoroDownloadProgress == null
          ? ''
          : ' (${(_kokoroDownloadProgress! * 100).toStringAsFixed(0)}%)';
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () {
            engine.cancelDownload();
            setState(() {
              _kokoroDownloading = false;
              _kokoroDownloadProgress = null;
            });
          },
          child: Text(
            'CANCEL KOKORO DOWNLOAD$pct',
            style: OutrideType.section(11).copyWith(
              color: OutrideColors.accent,
            ),
          ),
        ),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton(
        style: TextButton.styleFrom(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: () async {
          setState(() {
            _kokoroDownloading = true;
            _kokoroDownloadProgress = null;
          });
          final ok = await engine.ensureModelReady(
            onProgress: (fraction, _) {
              if (mounted) {
                setState(() => _kokoroDownloadProgress = fraction);
              }
            },
          );
          if (!mounted) return;
          setState(() => _kokoroDownloading = false);
          if (ok) {
            await _voiceManager.init();
          }
          if (mounted) setState(() {});
        },
        child: Text(
          'DOWNLOAD KOKORO VOICE MODEL (~310 MB)',
          style: OutrideType.section(11).copyWith(
            color: OutrideColors.accent,
          ),
        ),
      ),
    );
  }

  void _maybeScrollToBottom() {
    final count = _controller.messages.length;
    if (count == _lastMessageCount) return;
    _lastMessageCount = count;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  Future<void> _send(String raw, {bool fromVoice = false}) async {
    final text = raw.trim();
    if (text.isEmpty) return;
    // A voice utterance must not clobber a typed draft.
    if (!fromVoice) _composer.clear();
    // Text box stays alive: focus returns immediately so the
    // next message can be typed without clicking back in.
    _composerFocus.requestFocus();
    await _controller.submit(text);
    if (!mounted) return;
    setState(() {});
    _composerFocus.requestFocus();
    await _speakLastReply();
    if (mounted) _composerFocus.requestFocus();
  }

  Future<void> _speakLastReply() async {
    if (!_speakerOn) return;
    final messages = _controller.messages;
    // Speak EVERY new harness message in order — a checklist
    // step prompt followed by its action result must both be
    // heard, not just the last bubble.
    final fresh = <String>[];
    for (var i = _lastSpokenIndex + 1; i < messages.length; i++) {
      if (messages[i].role == ChatRole.harness) {
        fresh.add(messages[i].text);
      }
    }
    if (fresh.isEmpty) return;
    _lastSpokenIndex = messages.length - 1;
    for (final text in fresh) {
      _spokenQueue.add(text);
      _call?.setPlaybackActive(true, spokenText: _spokenQueue.first);
      if (mounted) setState(() {});
      try {
        await _speech.speak(text);
      } finally {
        _spokenQueue.remove(text);
        if (_spokenQueue.isEmpty) {
          _call?.setPlaybackActive(false);
        } else {
          _call?.setPlaybackActive(true,
              spokenText: _spokenQueue.first);
        }
        if (mounted) setState(() {});
      }
    }
  }

  /// Start the full-duplex voice call: mic stays alive, VAD
  /// endpoints utterances, Whisper transcribes, replies speak
  /// while capture continues, and speaking over a reply barges
  /// in (stops playback, takes the turn).
  Future<void> _startCall() async {
    if (_inCall || _callStarting) return;
    _callStarting = true;
    final gen = ++_callGeneration;
    try {
      await _startCallInner(gen);
    } finally {
      if (gen == _callGeneration) _callStarting = false;
    }
  }

  Future<void> _startCallInner(int gen) async {
    // Whisper model must exist before capture starts; the
    // tap-to-talk input owns provisioning.
    if (!_voiceInput.available) {
      final ok = await _voiceInput.initialize();
      if (!mounted || gen != _callGeneration) return;
      if (!ok) {
        _controller.addHarnessMessage(
          'Voice call isn’t available on this machine yet — the '
          'speech model could not be readied. Typed chat still works.',
        );
        setState(() {});
        return;
      }
    }
    final call = VoiceCallSession(
      onUtterance: (text) {
        if (!mounted) return;
        unawaited(_send(text, fromVoice: true));
      },
      onEchoDiscarded: () {
        if (!mounted) return;
        _controller.addHarnessMessage(
          'I heard my own voice echo through the speakers and '
          'ignored it. A headset makes interrupting cleaner.',
        );
        setState(() {});
      },
      onBargeIn: () {
        // He is talking over the reply: cut playback now.
        unawaited(_speech.stop());
      },
      onStateChanged: (state) {
        if (!mounted) return;
        setState(() => _callState = state);
      },
    );
    _call = call;
    final ok = await call.start();
    if (!mounted || gen != _callGeneration) {
      // Disposed / hung up while starting: mic off, no leak.
      await call.stop();
      if (identical(_call, call)) _call = null;
      return;
    }
    if (!ok) {
      _call = null;
      _controller.addHarnessMessage(
        'Couldn’t start the voice call — check the microphone. '
        'Typed chat still works.',
      );
    } else {
      _autopilot.reportVoice(micProven: true);
    }
    setState(() {});
  }

  Future<void> _hangUp() async {
    _callGeneration++;
    _callStarting = false;
    final call = _call;
    _call = null;
    await call?.stop();
    await _speech.stop();
    if (mounted) {
      setState(() => _callState = VoiceCallState.idle);
    }
  }

  Future<void> _onPhoneTap() async {
    if (_inCall || _callStarting) {
      await _hangUp();
    } else {
      await _startCall();
    }
  }

  Widget _speakerButton() => IconButton(
        tooltip: _speakerOn ? 'SPOKEN REPLIES ON' : 'SPOKEN REPLIES OFF',
        icon: Icon(
          _speakerOn ? Icons.volume_up : Icons.volume_off,
          color: _speakerOn ? OutrideColors.accent : OutrideColors.muted,
        ),
        onPressed: () {
          if (_speakerOn) unawaited(_speech.stop());
          setState(() => _speakerOn = !_speakerOn);
        },
      );

  Widget _undoButton() => ListenableBuilder(
        listenable: _controller,
        builder: (context, _) => IconButton(
          tooltip: 'UNDO LAST CHANGE',
          icon: const Icon(Icons.undo),
          onPressed: _controller.canUndo
              ? () => unawaited(_controller.undo().then(
                    (_) => _speakLastReply(),
                  ))
              : null,
        ),
      );

  String get _callStatusLine {
    if (!_inCall) return '';
    final what = _speaking
        ? 'SPEAKING — talk over me to interrupt'
        : switch (_callState) {
            VoiceCallState.hearing => 'HEARING YOU…',
            VoiceCallState.transcribing => 'THINKING…',
            _ => 'LISTENING',
          };
    return 'IN CALL · $what · tap phone to hang up';
  }

  @override
  Widget build(BuildContext context) {
    // The file store resolves asynchronously; until the controller
    // exists there is no transcript to show and no actions to offer.
    if (!_ready) {
      return Scaffold(
        appBar: widget.embedded
            ? null
            : AppBar(title: const Text('ASK OUTRIDE')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(
        title: const Text('ASK OUTRIDE'),
        actions: [_speakerButton(), _undoButton()],
      ),
      body: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          _maybeScrollToBottom();
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                child: ChatGlowContainer(
                  state: _glow,
                  borderRadius: 16,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'ASK OUTRIDE · $_glowWord',
                              style: OutrideType.section(11).copyWith(
                                color: OutrideColors.accent,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _liveLine(),
                              style: OutrideType.rowValue(
                                OutrideColors.onDark,
                              ).copyWith(fontSize: 12),
                            ),
                            if (_controller.activeSkillLabel != null)
                              Text(
                                _controller.activeSkillLabel!,
                                style: OutrideType.rowValue(
                                  OutrideColors.accent,
                                ).copyWith(fontSize: 11),
                              ),
                            if (_skillEngine != null && _skillsStore != null)
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton(
                                  style: TextButton.styleFrom(
                                    padding: EdgeInsets.zero,
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  onPressed: () async {
                                    await Navigator.of(context).push(
                                      MaterialPageRoute<void>(
                                        builder: (_) => ChatSkillsScreen(
                                          engine: _skillEngine!,
                                          store: _skillsStore!,
                                          onPackRevoked: _controller
                                              .cancelPendingForSkill,
                                        ),
                                      ),
                                    );
                                    if (mounted) {
                                      setState(() {});
                                      _composerFocus.requestFocus();
                                    }
                                  },
                                  child: Text(
                                    'SKILLS',
                                    style: OutrideType.section(11).copyWith(
                                      color: OutrideColors.accent,
                                    ),
                                  ),
                                ),
                              ),
                            if (_controller.codeExecutor.available)
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _controller.codeExecEnabled
                                          ? 'EXPERIMENTAL — full code '
                                              'execution is on. Snippets the '
                                              'AI runs are logged.'
                                          : 'Code execution is off — flip the '
                                              'switch to turn it back on.',
                                      style: const TextStyle(
                                        color: OutrideColors.muted,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ),
                                  Switch(
                                    // The ONLY way to flip the
                                    // kill-switch is this human tap.
                                    // It is deliberately not in
                                    // chatSettingSpecs and no Jev
                                    // action flips it, so code/the
                                    // model cannot re-enable its own
                                    // kill-switch — do not wire it
                                    // into the chat surface.
                                    value: _controller.codeExecEnabled,
                                    activeThumbColor: OutrideColors.accent,
                                    onChanged: (v) => unawaited(
                                      _controller.setCodeExecEnabled(v),
                                    ),
                                  ),
                                ],
                              ),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    _jevHubUrl.isEmpty
                                        ? 'EXPERIMENTAL — Jev shadow '
                                            'decider: no hub configured '
                                            '(OUTRIDE_JEV_HUB_URL), rules '
                                            'only.'
                                        : !_jevHubUsable
                                            ? 'EXPERIMENTAL — Jev shadow '
                                                'decider: hub URL refused '
                                                '(loopback/LAN only; no '
                                                'local sidecar on mobile), '
                                                'rules only.'
                                            : _jevShadowEnabled
                                                ? 'EXPERIMENTAL — Jev shadow '
                                                    'decider ON: log-only, '
                                                    'never actuates.'
                                                : 'EXPERIMENTAL — Jev shadow '
                                                    'decider off.',
                                    style: const TextStyle(
                                      color: OutrideColors.muted,
                                      fontSize: 11,
                                    ),
                                  ),
                                ),
                                Switch(
                                  // Human tap only; deliberately not
                                  // in chatSettingSpecs, so voice /
                                  // chat / the decider cannot flip it.
                                  value: _jevShadowEnabled,
                                  activeThumbColor: OutrideColors.accent,
                                  // Cannot pre-arm ON with no usable
                                  // hub (it would silently start in
                                  // a later hub build); turning a
                                  // persisted ON back off always
                                  // works.
                                  onChanged: (!_jevHubUsable &&
                                          !_jevShadowEnabled)
                                      ? null
                                      : (v) async {
                                          setState(
                                              () => _jevShadowEnabled = v);
                                          await _fileStore
                                              ?.saveJevShadowEnabled(v);
                                        },
                                ),
                              ],
                            ),
                            if (_jevShadowLast != null)
                              Text(
                                _jevShadowLast!,
                                style: const TextStyle(
                                  color: OutrideColors.muted,
                                  fontSize: 11,
                                ),
                              ),
                            if (_qwenDownloadButton() != null)
                              _qwenDownloadButton()!,
                            if (_kokoroDownloadButton() != null)
                              _kokoroDownloadButton()!,
                          ],
                        ),
                      ),
                      if (_controller.viewFilter != 'all')
                        InkWell(
                          onTap: () => unawaited(_send('show all')),
                          borderRadius: BorderRadius.circular(20),
                          child: OutrideChip(
                            label:
                                'ONLY ${_controller.viewFilter.toUpperCase()} ✕',
                            color: OutrideColors.accent,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (_modelManagers.isNotEmpty) _modelPickerRow(),
              _voicePickerRow(),
              if (widget.embedded)
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 12, 0),
                  child: Row(
                    children: [
                      _speakerButton(),
                      _undoButton(),
                      Text(
                        _speakerOn
                            ? 'SPOKEN REPLIES ON'
                            : 'SPOKEN REPLIES OFF',
                        style: OutrideType.rowValue(OutrideColors.muted)
                            .copyWith(fontSize: 11),
                      ),
                    ],
                  ),
                ),
              if (_inCall)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                  child: Row(
                    children: [
                      const Icon(Icons.call,
                          size: 14, color: OutrideColors.accent),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '$_callStatusLine · headset works best — '
                          'loud speakers can echo',
                          style: OutrideType.rowValue(OutrideColors.accent)
                              .copyWith(fontSize: 11),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: _controller.messages.isEmpty
                    ? const Center(
                        child: Text(
                          'Say hello — or tap the mic.',
                          style: TextStyle(
                            color: OutrideColors.muted,
                            fontSize: 13,
                          ),
                        ),
                      )
                    : ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.all(12),
                        itemCount: _controller.messages.length,
                        itemBuilder: (context, i) =>
                            _messageRow(_controller.messages[i]),
                      ),
              ),
              _composerRow(),
            ],
          );
        },
      ),
    );
  }

  Widget _messageRow(ChatMessage m) {
    final own = m.role == ChatRole.user;
    final bubble = OutridePanel(
      glow: own ? OutrideColors.accent : null,
      child: Text(
        m.text,
        style: const TextStyle(color: OutrideColors.onDark, fontSize: 15),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (own) const Spacer(),
          Flexible(flex: 4, child: bubble),
          if (!own) const Spacer(),
        ],
      ),
    );
  }

  Widget _composerRow() {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      decoration: const BoxDecoration(
        color: OutrideColors.surface,
        border: Border(top: BorderSide(color: OutrideColors.border)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Focus(
              // Enter sends; Shift+Enter is a newline. (A
              // multiline TextField otherwise treats Enter as a
              // newline and never submits.)
              onKeyEvent: (node, event) {
                // IME composition Enter confirms the composition,
                // it does not send. Key-repeat Enter is swallowed
                // so holding Enter cannot insert newlines.
                if (_composer.value.composing.isValid) {
                  return KeyEventResult.ignored;
                }
                if (event is KeyRepeatEvent &&
                    (event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey ==
                            LogicalKeyboardKey.numpadEnter)) {
                  return KeyEventResult.handled;
                }
                if (event is KeyDownEvent &&
                    (event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey ==
                            LogicalKeyboardKey.numpadEnter) &&
                    !HardwareKeyboard.instance.isShiftPressed) {
                  unawaited(_send(_composer.text));
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: TextField(
              controller: _composer,
              focusNode: _composerFocus,
              autofocus: true,
              maxLines: 4,
              minLines: 1,
              textInputAction: TextInputAction.send,
              textCapitalization: TextCapitalization.sentences,
              style: const TextStyle(color: OutrideColors.onDark),
              decoration: const InputDecoration(
                hintText: 'Ask Outride…',
                hintStyle: TextStyle(color: OutrideColors.muted),
                border: InputBorder.none,
              ),
              onSubmitted: (v) => unawaited(_send(v)),
              ),
            ),
          ),
          const SizedBox(width: 8),
          ChatGlowContainer(
            state: _glow,
            borderRadius: 24,
            child: IconButton(
              tooltip: _inCall ? 'HANG UP' : 'START VOICE CALL',
              icon: Icon(
                _inCall ? Icons.call_end : Icons.call,
                color: _inCall
                    ? OutrideColors.accent
                    : OutrideColors.onDark,
              ),
              onPressed: () => unawaited(_onPhoneTap()),
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'SEND',
            icon: const Icon(Icons.send, color: OutrideColors.accent),
            onPressed: () => unawaited(_send(_composer.text)),
          ),
        ],
      ),
    );
  }
}
