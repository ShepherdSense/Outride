/// Qwen 2.5 1.5B (heretic Q4_K_M) as the JevAction producer.
///
/// Flow per turn: guard check → confirmation check → (model
/// ready?) model turn → validate with [JevAction.tryParseJson] →
/// fall back to the rule-based parser on ANY failure. The model
/// gets the operator's words plus the small snapshot and must
/// return exactly one JevAction JSON object (constrained by the
/// JSON Schema in the engine call, and re-validated in Dart).
///
/// Ordering guarantees (the model NEVER decides these):
/// * Hard guards run on the operator's words BEFORE the model is
///   consulted — a forbidden request is refused without the model
///   ever seeing it, exactly as the rule-based parser refuses it.
/// * Yes/no answers to a pending one-line confirm are resolved
///   deterministically and NEVER sent to the model — an ambiguous
///   word must never execute a big change.
/// * A model answer that is malformed, unknown, or out of range is
///   rejected whole and the turn falls back to the rule-based
///   parser — never partially executed, never guessed at.
///
/// `run_dart` is the ONE exception to "the model never decides":
/// the action is schema-validated (code present, 1–8000 chars)
/// and needs a confirm like any big change, but its CODE is not
/// executor-validated — the code-exec branch routes it to the
/// interpreter unbound by the hard guards (Jeremy's explicit
/// FULL-scope decision, Dec 9 2026). The defensive-only refusal
/// for code lives in the system prompt as an instruction to the
/// model. The interpreter is in this build: a `run_dart` turn
/// runs through the dart_eval executor behind the bridged safe
/// surface (see chat_code_exec.dart), never as raw Dart.
library;

import 'dart:convert';

import 'chat_harness.dart';
import 'chat_qwen_model.dart';
class QwenJevProducer implements ChatIntentProducer {
  QwenJevProducer({
    required this.manager,
    this.fallback = const ChatIntentParser(),
    this.debugLog,
  });

  QwenModelManager manager; // switchable: Qwen default, LFM experimental

  /// Local diagnostic sink (one JSON line per turn: model state,
  /// fallback reason, action taken). Dec 12, 2026 live bug: the
  /// AI gave the same canned reply to everything and nothing on
  /// disk said why — [lastFallbackReason] existed but was never
  /// surfaced or logged. The screen wires this to
  /// `chat_debug_log.jsonl` in the app documents folder.
  final void Function(String line)? debugLog;

  final Stopwatch _turnWatch = Stopwatch();
  int _modelCalls = 0;

  void _log(String input, String outcome) {
    final sink = debugLog;
    if (sink == null) return;
    try {
      sink(
        '{"t":"${DateTime.now().toIso8601String()}",'
        '"input":${_jsonString(input)},'
        '"model":"${manager.spec.id}",'
        '"modelState":"${manager.state.name}",'
        '"outcome":${_jsonString(outcome)},'
        '"fallbackReason":${_jsonString(lastFallbackReason ?? '')},'
        '"ms":${_turnWatch.elapsedMilliseconds},'
        '"modelCalls":$_modelCalls}',
      );
    } catch (_) {
      // Diagnostics must never break a chat turn.
    }
  }

  static String _jsonString(String s) =>
      jsonEncode(s.length <= 200 ? s : '${s.substring(0, 200)}…');

  /// Contextual unknown reply. The rule parser's canned
  /// capabilities text is identical for every unmatched input —
  /// when the model path is down that reads as "same response no
  /// matter what I say" (Jeremy, Dec 12, 2026). Echo the words
  /// back, say plainly why the model didn't answer, and point at
  /// things that do work. Never the same text twice for two
  /// different inputs.
  String _unknownHint(String raw) {
    final trimmed = raw.trim();
    final heard =
        trimmed.length <= 80 ? trimmed : '${trimmed.substring(0, 80)}…';
    final why = switch (manager.state) {
      QwenModelState.ready =>
        'My language model is up but could not turn that into an '
            'action I trust, so I fell back to built-in commands.',
      QwenModelState.loading =>
        'My language model is still loading, so only built-in '
            'commands work right now.',
      QwenModelState.downloading =>
        'My language model is still downloading, so only built-in '
            'commands work right now.',
      QwenModelState.notDownloaded =>
        'My language model is not downloaded, so only built-in '
            'commands work right now.',
      QwenModelState.failed =>
        'My language model failed to load '
            '(${_short(manager.lastError ?? 'unknown error')}), so only '
            'built-in commands work right now.',
    };
    return 'I heard “$heard”, Jeremy, but I don’t have a way to '
        'act on that yet. $why Things I can do right now: '
        '“what’s connected?”, “explain that alert”, '
        '“start monitoring”, “turn the sensitivity down”, or '
        '“help” for the full list.';
  }

  /// Normalize the 1.5B model's known action-name confusions
  /// before validation (live evidence Dec 12, 2026: it emitted
  /// `speak_test{reply:"<joke>"}` for conversation and
  /// `status{topic:"cooperative"}` for a question — both
  /// rejected whole, so every turn fell back to the same canned
  /// reply). Remapping is narrow and the result still goes
  /// through full [JevAction.tryCreate] validation, including
  /// the chat output guard. Anything else stays rejected.
  JevAction? _parseModelAction(String? json) {
    if (json == null) return null;
    final direct = JevAction.tryParseJson(json);
    if (direct != null) return direct;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map<String, dynamic>) return null;
      final name = decoded['action'];
      final args = decoded['args'];
      if (name is! String || args is! Map<String, dynamic>) {
        return null;
      }
      // Conversation mislabeled as speak_test / help / status
      // carrying the reply text.
      final reply = args['reply'] ?? args['text'] ?? args['message'];
      if (reply is String &&
          (name == JevActions.speakTest ||
              name == JevActions.help ||
              name == JevActions.status ||
              name == JevActions.chat)) {
        return JevAction.tryCreate(
            JevActions.chat, {'reply': reply});
      }
      // Explain mislabeled as status carrying a topic.
      final topic = args['topic'];
      if (topic is String && name == JevActions.status) {
        return JevAction.tryCreate(
            JevActions.explain, {'topic': topic});
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Fall back to the rule parser, replacing its identical
  /// canned unknown text with a contextual one.
  ParsedChatInput _fallback(String raw, ChatParseContext ctx) {
    final parsed = fallback.parse(raw, ctx);
    if (parsed is ParsedUnknown &&
        parsed.hint == chatCapabilitiesText) {
      return ParsedUnknown(_unknownHint(raw));
    }
    return parsed;
  }

  /// The rule-based parser a failed model turn falls back to.
  final ChatIntentParser fallback;

  /// Plain reason the last turn fell back to the rule-based
  /// parser (null when the last model turn succeeded). For
  /// tests and honest reporting — the operator never sees model
  /// internals, just the (correct) rule-based answer.
  String? lastFallbackReason;

  @override
  String get description {
    switch (manager.state) {
      case QwenModelState.ready:
        return '${manager.spec.label} ready — language model on, '
            'built-in commands as fallback.';
      case QwenModelState.downloading:
        final pct = manager.downloadProgress >= 0
            ? ' (${(manager.downloadProgress * 100).round()}%)'
            : '';
        return '${manager.spec.label} downloading$pct — built-in commands '
            'until it is ready.';
      case QwenModelState.loading:
        return '${manager.spec.label} loading — built-in commands for now.';
      case QwenModelState.notDownloaded:
        return '${manager.spec.label} not downloaded — built-in commands. '
            'Download it (${manager.spec.displaySize}) to switch on the '
            'language model.';
      case QwenModelState.failed:
        return '${manager.spec.label} failed (${manager.lastError ?? 'unknown '
            'error'}) — built-in commands.';
    }
  }

  @override
  Future<ParsedChatInput> produce(
    String raw,
    ChatParseContext ctx,
    ChatModelSnapshot snapshot, {
    List<ChatMessage> history = const [],
    String? skillPrompt,
  }) async {
    _turnWatch
      ..reset()
      ..start();
    _modelCalls = 0;
    final input = ChatIntentParser.normalize(raw);
    if (input.isEmpty) return _fallback(raw, ctx);

    // 1. Hard guards on the operator's words, before the model.
    final refusal = chatGuardCheck(input);
    if (refusal != null) return ParsedRefusal(refusal);

    // 2. Confirmations are deterministic — never a model call.
    final confirmation = ChatIntentParser.tryConfirmation(input);
    if (confirmation != null) return confirmation;

    // 2b. Capability questions and small talk are deterministic
    // too. Live bug Dec 11, 2026: the model mapped "What can
    // you do?" and "What are your capabilities?" onto status
    // and dumped monitoring state instead of answering. These
    // phrasings never reach the model now.
    // Negated mutating commands keep their clarification —
    // pre-routes must not swallow the "don't".
    if (ChatIntentParser.isNegatedMutating(input)) {
      return _fallback(raw, ctx);
    }
    final conversational = ChatIntentParser.tryConversational(input);
    if (conversational != null) return ParsedAction(conversational);
    if (!ChatIntentParser.hasCommandVerb(input) &&
        (input.contains('what can you do') ||
            input.contains('what are your capabilities') ||
            input.contains('your capabilities') ||
            input.contains('what do you do') ||
            input.contains('what are your skills') ||
            input.contains('your skills') ||
            input.contains('what skills') ||
            input.contains('what are you able to do'))) {
      final act = JevAction.tryCreate(
          JevActions.explain, {'topic': 'capabilities'});
      if (act != null) return ParsedAction(act);
    }

    // Model-identity questions are deterministic too (live
    // Dec 14 2026: LFM mapped "What model are you running?"
    // onto stop_monitoring with invented args). The producer
    // knows which model is selected; answer honestly.
    if (!ChatIntentParser.hasCommandVerb(input) &&
        (input.contains('what model are you') ||
            input.contains('which model are you') ||
            input.contains('model are you running') ||
            input.contains('model are you using'))) {
      final act = JevAction.tryCreate(JevActions.chat, {
        'reply': manager.isReady
            ? 'I am running the ${manager.spec.label} model '
                'right here on this machine, behind the Jev '
                'action layer. Built-in commands stay as fallback.'
            : 'The ${manager.spec.label} model is selected but '
                'not loaded right now, so built-in commands are '
                'answering.',
      });
      if (act != null) return ParsedAction(act);
    }

    // Scan-for-sensors asks have no Jev action (live Dec 14:
    // "scan for new sensors" fell back). Answer with live
    // connected status; LAN scan stays one tap, never automatic.
    if (!input.contains('?') &&
        !RegExp(r"\b(don't|do not|never|how)\b").hasMatch(input) &&
        RegExp(r'\b(scan|search|look|check) for (new )?'
                r'(sensors?|devices?|radios?|nodes?)\b')
            .hasMatch(input)) {
      final act = JevAction.tryCreate(JevActions.status, {});
      if (act != null) {
        lastFallbackReason = null;
        _log(raw, 'rule-fast:status(scan-ask)');
        return ParsedAction(act);
      }
    }

    // Rule-first fast path (Dec 14 latency): a clear command the
    // deterministic parser already understands must not wait on
    // CPU inference over a ~1,400-token prompt. Conversational
    // actions (chat/explain/help) still go to the model, so
    // skill playbooks and nuance keep their path.
    final ruled = fallback.parse(raw, ctx);
    // Review B1: mutating fast-path only on clear imperative
    // form — never questions/hypotheticals/quotatives/compounds,
    // and setting actions still need explicit intent.
    const readOnly = {
      JevActions.status,
      JevActions.cameraStatus,
      JevActions.autopilotReport,
    };
    final imperative = RegExp(
            r'^(please )?(start|stop|turn|set|enable|disable|'
            r'ignore|unignore|undo|mark|raise|lower|increase|'
            r'decrease|mute|unmute|show|hide)\b')
        .hasMatch(input.trim());
    final fastOk = ruled is ParsedAction &&
        !const {JevActions.chat, JevActions.explain, JevActions.help}
            .contains(ruled.action.name) &&
        (readOnly.contains(ruled.action.name) ||
            (imperative &&
                !input.contains('?') &&
                !input.contains(' and ') &&
                jevSettingActionHasExplicitIntent(
                    ruled.action, input)));
    if (fastOk) {
      lastFallbackReason = null;
      _log(raw, 'rule-fast:${ruled.action.name}');
      return ruled;
    }

    // 3. Model absent or failed: the rule-based parser IS the turn.
    if (!manager.isReady) {
      lastFallbackReason = 'model not ready (${manager.state.name})';
      _log(raw, 'fallback:model-not-ready');
      return _fallback(raw, ctx);
    }

    // 4. Model turn. A throw/timeout falls back whole. A reply
    // that is not a valid JevAction gets ONE repair retry —
    // plain prompt, no skill block, explicit format reminder —
    // because a single malformed sample from a 1.5B model must
    // not silently degrade every turn to the canned fallback
    // (Dec 12, 2026 same-response bug). Output is still never
    // partially executed: the retry goes through the same
    // validation, and a second failure falls back whole.
    try {
      _modelCalls++;
      var reply = await manager.completeJson(
        systemPrompt: qwenSystemPrompt,
        userPrompt: buildQwenUserMessage(raw.trim(), snapshot,
            history: history, skillPrompt: skillPrompt),
        jsonSchema: qwenJevJsonSchema,
      );
      var json = extractJsonObject(reply);
      var action = _parseModelAction(json);
      if (action == null && json == null) {
        // Repair retry ONLY for unparseable output. A parsed but
        // rejected action (unknown name, out-of-range arg, or a
        // chat reply the output guard refused) falls back whole
        // — never give the model a second sample to rephrase
        // past a safety rejection.
        final firstBad = _short(reply);
        _modelCalls++;
        reply = await manager.completeJson(
          systemPrompt: qwenSystemPrompt,
          userPrompt: '${buildQwenUserMessage(raw.trim(), snapshot, history: history)}\n'
              'Reply with exactly one JSON object: '
              '{"action":"<name>","args":{...}}. For conversation '
              'use {"action":"chat","args":{"reply":"<short reply>"}}.',
          jsonSchema: qwenJevJsonSchema,
        );
        json = extractJsonObject(reply);
        action = _parseModelAction(json);
        if (action == null) {
          lastFallbackReason =
              'model reply was not a valid JevAction after retry: '
              'first=$firstBad second=${_short(reply)}';
          _log(raw, 'fallback:invalid-model-reply');
          return _fallback(raw, ctx);
        }
        if (!jevSettingActionHasExplicitIntent(action, input)) {
          lastFallbackReason =
              'model setting action without explicit intent: ${action.name}';
          _log(raw, 'fallback:intent-gate:${action.name}');
          return _fallback(raw, ctx);
        }
        // A retry must not turn a question into a mutation:
        // mutating retry actions need a command verb in
        // Jeremy's own words.
        const readOnly = {
          JevActions.chat, JevActions.status, JevActions.explain,
          JevActions.help, JevActions.cameraStatus,
          JevActions.autopilotReport,
        };
        if (!readOnly.contains(action.name) &&
            !ChatIntentParser.hasCommandVerb(input)) {
          lastFallbackReason =
              'retry reply was mutating (${action.name}) with no '
              'command verb; refused';
          _log(raw, 'fallback:retry-mutating:${action.name}');
          return _fallback(raw, ctx);
        }
        lastFallbackReason = null;
        _log(raw, 'model-retry:${action.name}');
        return ParsedAction(action);
      }
      if (action == null) {
        // Parsed JSON, rejected action (live Dec 14 2026: LFM
        // emitted stop_monitoring with invented args for plain
        // questions). ONE repair retry with explicit valid
        // shapes. Safety is unchanged: the retry goes through
        // the same Jev validation, chat output guard, and
        // explicit-intent gate below — a rephrased mutating
        // action still cannot execute without Jeremy's words
        // naming it.
        // Never retry a guard rejection: chat/run_dart content
        // refused by validation stays refused (Dec 12 test).
        String? rejectedName;
        var carriesContent = false;
        try {
          final d = jsonDecode(json!);
          if (d is Map<String, dynamic>) {
            rejectedName = (d['action'] as String?)?.toLowerCase();
            final a = d['args'];
            if (a is Map<String, dynamic>) {
              carriesContent = a.containsKey('reply') ||
                  a.containsKey('text') ||
                  a.containsKey('message') ||
                  a.containsKey('code');
            }
          }
        } catch (_) {}
        if (carriesContent ||
            rejectedName == JevActions.chat ||
            rejectedName == JevActions.runDart) {
          lastFallbackReason =
              'model action rejected by validation: ${_short(reply)}';
          _log(raw, 'fallback:rejected-model-action');
          return _fallback(raw, ctx);
        }
        final firstBad = _short(reply);
        _modelCalls++;
        reply = await manager.completeJson(
          systemPrompt: qwenSystemPrompt,
          userPrompt: '${buildQwenUserMessage(raw.trim(), snapshot, history: history)}\n'
              'Your last reply was rejected: $firstBad\n'
              'Reply with exactly one JSON object and ONLY the '
              'args shown. Questions are never commands: use '
              '{"action":"chat","args":{"reply":"<short reply>"}} '
              'for conversation, {"action":"status","args":{}} '
              'for what is connected, '
              '{"action":"explain","args":{"topic":"capabilities"}} '
              'for skills. Never invent arg names.',
          jsonSchema: qwenJevJsonSchema,
        );
        json = extractJsonObject(reply);
        action = _parseModelAction(json);
        // Repair replies may only be read-only/conversational.
        // A rejected mutating action must never be "repaired"
        // into a valid mutating one off a plain question — the
        // intent gate only covers setting actions.
        const repairAllowed = {
          JevActions.chat,
          JevActions.status,
          JevActions.explain,
          JevActions.help,
          JevActions.cameraStatus,
          JevActions.autopilotReport,
        };
        if (action != null && !repairAllowed.contains(action.name)) {
          lastFallbackReason =
              'repair reply was mutating (${action.name}); refused';
          _log(raw, 'fallback:repair-mutating:${action.name}');
          return _fallback(raw, ctx);
        }
        if (action == null) {
          lastFallbackReason =
              'model action rejected by validation after repair '
              'retry: first=$firstBad second=${_short(reply)}';
          _log(raw, 'fallback:rejected-model-action');
          return _fallback(raw, ctx);
        }
        if (!jevSettingActionHasExplicitIntent(action, input)) {
          lastFallbackReason =
              'model setting action without explicit intent: ${action.name}';
          _log(raw, 'fallback:intent-gate:${action.name}');
          return _fallback(raw, ctx);
        }
        lastFallbackReason = null;
        _log(raw, 'model-repair:${action.name}');
        return ParsedAction(action);
      }
      if (!jevSettingActionHasExplicitIntent(action, input)) {
        lastFallbackReason =
            'model setting action without explicit intent: ${action.name}';
        _log(raw, 'fallback:intent-gate:${action.name}');
        return _fallback(raw, ctx);
      }
      lastFallbackReason = null;
      _log(raw, 'model:${action.name}');
      return ParsedAction(action);
    } catch (e) {
      lastFallbackReason = 'model turn failed: $e';
      _log(raw, 'fallback:model-threw');
      return _fallback(raw, ctx);
    }
  }

  static String _short(String s) =>
      s.length <= 80 ? s : '${s.substring(0, 77)}…';
}
