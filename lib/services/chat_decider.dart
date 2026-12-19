/// Local "Jev" decision-model trial — SHADOW MODE ONLY.
///
/// Architecture (NanoJev-style pipeline, our own head, our own
/// data): a small frozen US backbone (DeBERTa-v3-large, Microsoft, MIT) with a
/// decision head WE train on Outride parser-corpus / sim-state
/// labels, served by a localhost/LAN sidecar speaking a typed
/// Choice / Score / Noul protocol (`POST /v1/systemone`). The
/// games checkpoint from the upstream demo is never used; the
/// training pipeline lives in `tools/jev_trial/`.
///
/// Safety contract — structural, not a flag someone can flip:
///  * Rule-first (hermes pre-rules pattern): the deterministic
///    [RuleBasedChatProducer] runs first. Actions, hard-guard
///    refusals, and confirmations return untouched — they NEVER
///    reach the decider. Only [ParsedUnknown] is offered to it.
///  * Shadow only: [DeciderChatProducer] ALWAYS returns the
///    original [ParsedUnknown]. There is no code path from a
///    decider answer to a [ParsedAction], so the decider cannot
///    actuate anything, at any confidence, ever, in this build.
///    It only logs choice / score / margin / noul for offline
///    calibration audit (AnyJev pattern).
///  * Ambient speech never changes a setting: a Noul question
///    ("is this a command addressed to Outride?") plus the
///    explicit-intent gate are evaluated and logged; setting
///    candidates are only even offered when the operator's own
///    words name that setting family.
///  * Confirm-first preserved: the shadow log records
///    [jevNeedsConfirm] for the would-be action, so the audit
///    shows exactly which proposals would have asked first.
///  * Candidates exclude `run_dart`, `chat` (free-text reply),
///    and every secret / trust-state setting. Choice-only: the
///    decider picks among validated [JevAction] templates; it
///    never invents values, hosts, URLs, or code.
///  * Default OFF, fail-open: no hub URL configured = rules only.
///    Decider down / slow / malformed = original unknown reply,
///    logged, never an error to the operator.
///  * Platform split (docs/jev-architecture-split.md): the heavy
///    model lives ONLY in a Windows-hub sidecar process. The
///    mobile/EUD build never bundles or loads a model; at most
///    it is a thin LAN client to the hub, and offline it is
///    exactly today's deterministic engine.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'chat_harness.dart';

// ------------------------------------------------------------------
// Typed Choice / Score / Noul protocol (SystemOne-shaped)
// ------------------------------------------------------------------

/// One typed question for the decider. Sealed: a question is a
/// choice among named criteria, a graded score over ordered
/// levels, or a noul (probability the proposition is true).
sealed class DeciderQuestion {
  const DeciderQuestion(this.id, this.instructions);
  final String id;
  final String instructions;
  Map<String, Object?> toJson();
}

/// Pick exactly one of [criteria] (key -> plain description).
class ChoiceQuestion extends DeciderQuestion {
  const ChoiceQuestion(super.id, super.instructions, this.criteria);
  final Map<String, String> criteria;
  @override
  Map<String, Object?> toJson() => {
        'type': 'choice',
        'instructions': instructions,
        'criteria': criteria,
      };
}

/// Grade the state on ordered [levels] (index = score).
class ScoreQuestion extends DeciderQuestion {
  const ScoreQuestion(super.id, super.instructions, this.levels);
  final List<String> levels;
  @override
  Map<String, Object?> toJson() => {
        'type': 'score',
        'instructions': instructions,
        'criteria': levels,
      };
}

/// Probability the proposition is true. [trueCriteria] /
/// [falseCriteria] describe each side so the head is trained and
/// audited against explicit definitions, not vibes.
class NoulQuestion extends DeciderQuestion {
  const NoulQuestion(
    super.id,
    super.instructions, {
    required this.trueCriteria,
    required this.falseCriteria,
  });
  final String trueCriteria;
  final String falseCriteria;
  @override
  Map<String, Object?> toJson() => {
        'type': 'noul',
        'instructions': instructions,
        'criteria': {'true': trueCriteria, 'false': falseCriteria},
      };
}

/// One decider request: a small state object (operator words +
/// coarse snapshot, no addresses, no secrets, no setting values)
/// and the typed questions to answer about it.
class DeciderRequest {
  const DeciderRequest({required this.state, required this.questions});
  final Map<String, Object?> state;
  final List<DeciderQuestion> questions;

  Map<String, Object?> toJson() => {
        'state': state,
        'questions': {for (final q in questions) q.id: q.toJson()},
      };
}

sealed class DeciderAnswer {
  const DeciderAnswer();
}

/// Choice answer: winning [choice], full [probabilities] over
/// the criteria, and [margin] (top minus runner-up) — the audit
/// cares about margin, not just the winner.
class ChoiceAnswer extends DeciderAnswer {
  const ChoiceAnswer(this.choice, this.probabilities);
  final String choice;
  final Map<String, double> probabilities;
  double get confidence => probabilities[choice] ?? 0;
  double get margin {
    final sorted = probabilities.values.toList()
      ..sort((a, b) => b.compareTo(a));
    if (sorted.isEmpty) return 0;
    return sorted.first - (sorted.length > 1 ? sorted[1] : 0);
  }
}

/// Score answer: expected [score] over the levels plus the
/// per-level [probabilities].
class ScoreAnswer extends DeciderAnswer {
  const ScoreAnswer(this.score, this.probabilities);
  final double score;
  final Map<String, double> probabilities;
  double get confidence =>
      probabilities.values.fold(0.0, (a, b) => b > a ? b : a);
}

/// Noul answer: probability the proposition is true, 0..1.
class NoulAnswer extends DeciderAnswer {
  const NoulAnswer(this.probabilityTrue);
  final double probabilityTrue;
}

class DeciderResponse {
  const DeciderResponse(this.answers, {this.model});
  final Map<String, DeciderAnswer> answers;
  final String? model;

  ChoiceAnswer? choice(String id) =>
      answers[id] is ChoiceAnswer ? answers[id]! as ChoiceAnswer : null;
  ScoreAnswer? score(String id) =>
      answers[id] is ScoreAnswer ? answers[id]! as ScoreAnswer : null;
  NoulAnswer? noul(String id) =>
      answers[id] is NoulAnswer ? answers[id]! as NoulAnswer : null;
}

/// The decider seam. Implementations: [HttpChatDecider] (hub
/// sidecar) and test fakes. Throws on any failure — the wrapper
/// fails open.
abstract class ChatDecider {
  Future<DeciderResponse> decide(DeciderRequest request);
  String get description;
}

/// Parse + validate a `/v1/systemone` response body against the
/// request that was sent. Anything malformed, out of range, or
/// naming a choice that was never offered throws [FormatException]
/// (wrapper fails open). Probabilities are clamped to 0..1 and
/// renormalized so a sloppy head cannot report 140% confidence.
DeciderResponse parseDeciderResponse(String body, DeciderRequest request) {
  final decoded = jsonDecode(body);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('decider response is not an object');
  }
  final rawAnswers = decoded['answers'];
  if (rawAnswers is! Map<String, dynamic>) {
    throw const FormatException('decider response has no answers');
  }
  Map<String, double> probs(Object? raw, Set<String> allowed) {
    if (raw is! Map) throw const FormatException('probabilities missing');
    final out = <String, double>{};
    for (final e in raw.entries) {
      final k = '${e.key}';
      final v = e.value;
      if (!allowed.contains(k) || v is! num || !v.isFinite || v < 0) {
        throw FormatException('bad probability entry $k');
      }
      // Weights, renormalized below: a sloppy head reporting
      // 8/2 still yields 0.8/0.2, never 140% confidence.
      out[k] = v.toDouble();
    }
    final sum = out.values.fold(0.0, (a, b) => a + b);
    if (sum <= 0) throw const FormatException('probabilities sum to zero');
    return {for (final e in out.entries) e.key: e.value / sum};
  }

  final answers = <String, DeciderAnswer>{};
  for (final q in request.questions) {
    final raw = rawAnswers[q.id];
    if (raw is! Map<String, dynamic>) {
      throw FormatException('missing answer for ${q.id}');
    }
    switch (q) {
      case ChoiceQuestion():
        final choice = raw['choice'];
        if (choice is! String || !q.criteria.containsKey(choice)) {
          throw FormatException('choice not among criteria for ${q.id}');
        }
        answers[q.id] = ChoiceAnswer(
            choice, probs(raw['probabilities'], q.criteria.keys.toSet()));
      case ScoreQuestion():
        final p = probs(raw['probabilities'],
            {for (var i = 0; i < q.levels.length; i++) '$i'});
        var expected = 0.0;
        p.forEach((k, v) => expected += int.parse(k) * v);
        answers[q.id] = ScoreAnswer(expected, p);
      case NoulQuestion():
        final v = raw['noul'] ?? raw['probability_true'];
        if (v is! num || !v.isFinite) {
          throw FormatException('bad noul for ${q.id}');
        }
        answers[q.id] = NoulAnswer(v.toDouble().clamp(0.0, 1.0));
    }
  }
  final model = decoded['model'];
  return DeciderResponse(answers, model: model is String ? model : null);
}

// ------------------------------------------------------------------
// Platform split: Windows hub sidecar vs mobile/EUD thin client
// ------------------------------------------------------------------

/// Where this build runs, for decider purposes. The heavy model
/// is a separate sidecar process that may only exist beside the
/// Windows hub build; mobile/EUD is a thin client at most.
enum JevHostKind { windowsHub, mobileEud, other }

JevHostKind jevHostKindFor(TargetPlatform platform, {bool isWeb = false}) {
  if (isWeb) return JevHostKind.other;
  return switch (platform) {
    TargetPlatform.windows => JevHostKind.windowsHub,
    TargetPlatform.android || TargetPlatform.iOS => JevHostKind.mobileEud,
    _ => JevHostKind.other,
  };
}

/// True only where a local GPU decision-model sidecar may run.
/// Mobile NEVER bundles or loads the heavy model — this gate is
/// the enforcement point, and no model asset ships in the app
/// bundle on any platform (the sidecar is installed separately
/// on the hub, like the LiveKit trial server).
bool jevLocalSidecarAllowed(TargetPlatform platform, {bool isWeb = false}) =>
    jevHostKindFor(platform, isWeb: isWeb) == JevHostKind.windowsHub;

/// True when [host] names this same device (loopback). A loopback
/// hub URL means "a sidecar beside this app", which is only ever
/// allowed on the Windows hub — on mobile it would imply a local
/// model, so the builder refuses it there (thin LAN client only).
bool jevIsLoopbackHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h == '::1') return true;
  final parts = h.split('.').map(int.tryParse).toList();
  return parts.length == 4 &&
      parts.every((v) => v != null && v >= 0 && v <= 255) &&
      parts[0] == 127;
}

/// Whether [config] may construct a decider client on this
/// platform at all (the live operator toggle is a second,
/// per-turn gate in [DeciderChatProducer.enabled]):
///  * Windows hub: loopback or LAN hub.
///  * Mobile/EUD: non-loopback LAN hub only (thin client; a
///    loopback URL would mean a local sidecar/model — refused).
///  * Anything else (web, macOS, Linux): no decider, rules only.
bool jevDeciderUsableOnPlatform(
  JevDeciderConfig config,
  TargetPlatform platform, {
  bool isWeb = false,
}) {
  if (!config.shadowEnabled) return false;
  final endpoint = config.hubEndpoint;
  if (endpoint == null) return false;
  return switch (jevHostKindFor(platform, isWeb: isWeb)) {
    JevHostKind.windowsHub => true,
    JevHostKind.mobileEud => !jevIsLoopbackHost(endpoint.host),
    JevHostKind.other => false,
  };
}

/// Decider configuration. Default: shadow OFF and no hub URL —
/// exactly today's deterministic engine, zero network calls.
class JevDeciderConfig {
  const JevDeciderConfig({
    this.shadowEnabled = false,
    this.hubUrl,
    this.timeout = const Duration(seconds: 2),
  });

  /// Construction permit: false (default) means
  /// [buildDeciderChatProducer] returns the rule producer
  /// unchanged, whatever the live toggle says. The screen passes
  /// true only to allow the wrapper to exist beside a configured
  /// hub; the operator's human-tap toggle (default OFF, persisted,
  /// never in [chatSettingSpecs], so voice/chat/the decider
  /// itself cannot flip it) is the per-turn gate. Both must pass
  /// before any network call happens.
  final bool shadowEnabled;

  /// Hub sidecar base URL, e.g. `http://127.0.0.1:8791` on the
  /// Windows hub or `http://192.168.1.50:8791` from a phone on
  /// the same LAN. Null (default) = no decider, rules only.
  final String? hubUrl;
  final Duration timeout;

  /// Validated hub endpoint, or null when unset/invalid. Only
  /// loopback, RFC1918 LAN, or `.local` hosts over plain http —
  /// operator words never leave the local network, and a public
  /// URL pasted by mistake is refused, not dialed.
  Uri? get hubEndpoint {
    final raw = hubUrl?.trim();
    if (raw == null || raw.isEmpty) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return null;
    if (uri.userInfo.isNotEmpty) return null;
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return null;
    if (!_isLocalHost(uri.host)) return null;
    return uri.replace(path: '/v1/systemone', query: null, fragment: null);
  }

  bool get usable => shadowEnabled && hubEndpoint != null;

  static bool _isLocalHost(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' || h == '::1' || h.endsWith('.local')) return true;
    final parts = h.split('.').map(int.tryParse).toList();
    if (parts.length != 4 ||
        parts.any((p) => p == null || p < 0 || p > 255)) {
      return false;
    }
    final a = parts[0]!, b = parts[1]!;
    return a == 127 || // loopback
        a == 10 || // RFC1918
        (a == 172 && b >= 16 && b <= 31) || // RFC1918
        (a == 192 && b == 168); // RFC1918
  }
}

/// Optional store capability: the shadow-mode opt-in. Separate
/// interface like [CodeExecSwitchStore], opposite default: a
/// missing/corrupt record means OFF. Implemented by the file
/// store; a store without it means the toggle is session-only
/// and starts OFF.
abstract class JevShadowSwitchStore {
  Future<bool> loadJevShadowEnabled();
  Future<void> saveJevShadowEnabled(bool enabled);
}

// ------------------------------------------------------------------
// HTTP decider (hub sidecar client — thin on every platform)
// ------------------------------------------------------------------

typedef DeciderHttpPost = Future<({int status, String body})> Function(
    Uri url, String body, Duration timeout);

Future<({int status, String body})> _defaultPost(
    Uri url, String body, Duration timeout) async {
  // Redirects are NOT followed: the endpoint was validated as
  // loopback/LAN, and a 3xx from a LAN box must not be able to
  // bounce operator words to a public URL. A redirect status is
  // returned as-is and the caller fails open on non-200.
  final client = http.Client();
  try {
    final request = http.Request('POST', url)
      ..headers['content-type'] = 'application/json'
      ..body = body
      ..followRedirects = false;
    final streamed = await client.send(request).timeout(timeout);
    final text = await streamed.stream.bytesToString().timeout(timeout);
    return (status: streamed.statusCode, body: text);
  } finally {
    client.close();
  }
}

/// Talks to the hub sidecar's `/v1/systemone`. Contains no model
/// and loads none — safe to construct on mobile; it is only ever
/// constructed when [jevDeciderUsableOnPlatform] passes.
class HttpChatDecider implements ChatDecider {
  HttpChatDecider(this.endpoint,
      {this.timeout = const Duration(seconds: 2), DeciderHttpPost? post})
      : _post = post ?? _defaultPost;

  final Uri endpoint;
  final Duration timeout;
  final DeciderHttpPost _post;

  @override
  Future<DeciderResponse> decide(DeciderRequest request) async {
    final r = await _post(endpoint, jsonEncode(request.toJson()), timeout);
    if (r.status != 200) {
      throw StateError('decider hub returned HTTP ${r.status}');
    }
    return parseDeciderResponse(r.body, request);
  }

  @override
  String get description =>
      'Jev shadow decider via hub $endpoint (log-only, never actuates).';
}

// ------------------------------------------------------------------
// Candidates: validated action templates the decider may pick from
// ------------------------------------------------------------------

/// Setting keys the decider may NEVER be offered, even if they
/// later appear in [chatSettingSpecs]: secrets, trust state,
/// identity/endpoint registries, and session-wiping switches.
/// (String/int/double settings are also never offered — the
/// decider is choice-only and does not extract values.)
const Set<String> jevDeciderExcludedSettings = {
  'arcgis_api_key', // secret (not in specs; belt and braces)
  'trusted_sources', // trust registry
  'friendly_serials', // identity registry
  'zmeta_ingest_url', 'zmeta_ingest_fp', 'zmeta_joined_platform_id',
  'zerotier_network_id', 'zerotier_node_id', 'zerotier_ip',
  'zmeta_target_zt', 'radio_ip', 'subnet',
  'simulated_mode', // session-wiping; Settings screen only
};

/// Action names the decider may never pick: code execution and
/// free-text chat are outside a choice head's competence and
/// outside this trial's scope, full stop.
const Set<String> jevDeciderExcludedActions = {
  JevActions.runDart,
  JevActions.chat,
};

/// The noul candidate id: "none of these / not a command".
const String jevNoulCandidate = 'none_of_these';

/// One candidate the decider can choose. [action] is a validated
/// [JevAction] template, or null for the noul candidate.
class DeciderCandidate {
  const DeciderCandidate(this.id, this.description, this.action);
  final String id;
  final String description;
  final JevAction? action;
  bool get wouldNeedConfirm => action != null && jevNeedsConfirm(action!);
}

/// Build the candidate set for one unknown input. Base intents
/// are always offered; bool-setting toggles are offered ONLY
/// when the operator's words name that setting family (ambient
/// speech therefore cannot even be scored against a setting
/// change it never mentioned). Capped so the choice head stays
/// small and auditable.
List<DeciderCandidate> jevDeciderCandidates(String rawInput) {
  JevAction a(String name, [Map<String, Object?> args = const {}]) =>
      JevAction.tryCreate(name, args)!;
  final out = <DeciderCandidate>[
    const DeciderCandidate(
        jevNoulCandidate,
        'None of these: ambient speech, small talk, or not a command '
        'addressed to Outride.',
        null),
    DeciderCandidate(
        'status',
        'Report what is connected and what '
            'the links are doing.',
        a(JevActions.status)),
    DeciderCandidate(
        'camera_status',
        'Report the camera: identity, '
            'capabilities, what it sees.',
        a(JevActions.cameraStatus)),
    DeciderCandidate(
        'autopilot_report',
        'Report what the autopilot '
            'changed by itself.',
        a(JevActions.autopilotReport)),
    DeciderCandidate('help', 'Show the command list.', a(JevActions.help)),
    DeciderCandidate(
        'explain_alert',
        'Explain the latest alert / '
            'what the verdict means.',
        a(JevActions.explain, {'topic': 'alert'})),
    DeciderCandidate(
        'explain_capabilities',
        'Explain what Outride '
            'can and cannot do.',
        a(JevActions.explain, {'topic': 'capabilities'})),
    DeciderCandidate(
        'start_monitoring', 'Start monitoring.', a(JevActions.startMonitoring)),
    DeciderCandidate(
        'stop_monitoring',
        'Stop monitoring (asks '
            'first).',
        a(JevActions.stopMonitoring)),
    DeciderCandidate(
        'sensitivity_up',
        'Make detection one step '
            'more sensitive.',
        a(JevActions.sensitivityStep, {'direction': 'up', 'steps': 1})),
    DeciderCandidate(
        'sensitivity_down',
        'Make detection one step '
            'less sensitive / quieter.',
        a(JevActions.sensitivityStep, {'direction': 'down', 'steps': 1})),
    DeciderCandidate('undo', 'Undo the last change.', a(JevActions.undo)),
    DeciderCandidate(
        'speak_test', 'Speak a voice test.', a(JevActions.speakTest)),
    DeciderCandidate('view_all', 'Show all tracks.',
        a(JevActions.setViewFilter, {'filter': 'all'})),
  ];

  // Whole-word matching only: substring matching offered CoT
  // settings for "scotch" and tile 1:1 for "phone" (contains
  // "one"). A setting is offered only when one of its name words
  // is actually a word the operator said.
  final words = ChatIntentParser.normalize(rawInput)
      .split(RegExp(r"[^a-z0-9']+"))
      .where((w) => w.isNotEmpty)
      .toSet();
  const generic = {'enabled', 'disabled', 'auto', 'mode'};
  for (final e in chatSettingSpecs.entries) {
    if (out.length >= 24) break;
    final key = e.key;
    if (jevDeciderExcludedSettings.contains(key)) continue;
    if (e.value.type != 'bool') continue; // choice-only: no values
    final tokens =
        key.split('_').where((t) => t.length >= 3 && !generic.contains(t));
    if (!tokens.any(words.contains)) continue; // must be named
    for (final on in [true, false]) {
      final action = JevAction.tryCreate(
          JevActions.setSetting, {'setting': key, 'value': on});
      if (action == null) continue;
      out.add(DeciderCandidate(
        'set_${key}_${on ? 'on' : 'off'}',
        // Honest confirm wording: alerts-on re-arms without a
        // confirm (jevNeedsConfirm); everything else asks first.
        'Turn ${e.value.label} ${on ? 'on' : 'off'}'
        '${jevNeedsConfirm(action) ? ' (asks first)' : ''}.',
        action,
      ));
    }
  }
  // Structural guarantee, checked again here so a future edit to
  // the table above cannot smuggle an excluded action in.
  out.removeWhere((c) =>
      c.action != null && jevDeciderExcludedActions.contains(c.action!.name));
  return out;
}

// ------------------------------------------------------------------
// Shadow log
// ------------------------------------------------------------------

/// One shadow-mode audit record. [wouldExecute] is always false
/// in this build — it exists so the log format already carries
/// the field a future, separately-approved actuation trial
/// would flip, and so audits can assert it never flipped here.
class DeciderShadowEntry {
  const DeciderShadowEntry({
    required this.input,
    required this.verdict,
    this.choice,
    this.choiceProbability,
    this.margin,
    this.noulProbability,
    this.score,
    this.wouldNeedConfirm = false,
    this.explicitIntent = false,
    this.model,
    this.error,
  });

  final String input;

  /// shadow_would_act | shadow_below_threshold | shadow_ambient |
  /// shadow_none_of_these | fail_open
  final String verdict;
  final String? choice;
  final double? choiceProbability;
  final double? margin;

  /// P(this is a command addressed to Outride).
  final double? noulProbability;

  /// Addressedness grade, 0 (ambient) .. 2 (clear command).
  final double? score;
  final bool wouldNeedConfirm;
  final bool explicitIntent;
  final String? model;
  final String? error;

  bool get wouldExecute => false;

  Map<String, Object?> toJson() => {
        'ts': DateTime.now().toUtc().toIso8601String(),
        'input': input,
        'verdict': verdict,
        'choice': choice,
        'choice_probability': choiceProbability,
        'margin': margin,
        'noul_probability': noulProbability,
        'score': score,
        'would_need_confirm': wouldNeedConfirm,
        'explicit_intent': explicitIntent,
        'would_execute': wouldExecute,
        'model': model,
        'error': error,
      };
}

typedef DeciderShadowSink = void Function(DeciderShadowEntry entry);

// ------------------------------------------------------------------
// Rule-first shadow wrapper
// ------------------------------------------------------------------

/// Wraps the deterministic producer. Rules decide everything
/// they can; the decider only ever SEES a [ParsedUnknown], only
/// when [enabled] (operator opt-in, default off), and its answer
/// only ever reaches the shadow log. The operator-visible result
/// is byte-identical to the rule-only build.
class DeciderChatProducer implements ChatIntentProducer {
  DeciderChatProducer({
    required this.inner,
    required this.decider,
    required this.enabled,
    this.onShadow,
    this.minChoiceProbability = 0.55,
    this.minMargin = 0.15,
    this.minNoulProbability = 0.6,
    this.minScore = 1.0,
  });

  final ChatIntentProducer inner;
  final ChatDecider decider;

  /// Live opt-in check (Settings toggle). Read per turn so
  /// flipping it off takes effect immediately.
  final bool Function() enabled;
  final DeciderShadowSink? onShadow;

  /// Audit thresholds: a proposal counts as "would act" in the
  /// log only above all of these. They gate the LOG VERDICT
  /// only — nothing actuates at any value.
  final double minChoiceProbability;
  final double minMargin;
  final double minNoulProbability;
  final double minScore;

  @override
  Future<ParsedChatInput> produce(
    String raw,
    ChatParseContext ctx,
    ChatModelSnapshot snapshot, {
    List<ChatMessage> history = const [],
    String? skillPrompt,
  }) async {
    // Pre-rules: guards, confirmations, and every command the
    // deterministic engine understands are settled here and
    // never reach the decider.
    final parsed = await inner.produce(raw, ctx, snapshot,
        history: history, skillPrompt: skillPrompt);
    if (parsed is! ParsedUnknown) return parsed;
    // Everything shadow-side is fail-open, including the toggle
    // check, candidate construction, and the log sink itself: a
    // throwing sink must never break the operator's reply.
    try {
      if (!enabled()) return parsed;
    } catch (_) {
      return parsed;
    }
    try {
      final candidates = jevDeciderCandidates(raw);
      final byId = {for (final c in candidates) c.id: c};
      final request = DeciderRequest(
        state: {
          'input': raw,
          // Coarse snapshot only: no addresses, no setting values,
          // no secrets — the head needs context, not state dumps.
          'polling': snapshot.polling,
          'simulated': snapshot.simulatedMode,
          'drivers': snapshot.driverCount,
          'links': snapshot.linkCount,
          'disturbed_links': snapshot.disturbedLinks.length,
          'has_events': ctx.hasEvents,
        },
        questions: [
          ChoiceQuestion(
            'intent',
            'Which single Outride intent, if any, is the operator '
                'asking for? Choose none_of_these for ambient speech, '
                'small talk, or anything not addressed to Outride.',
            {for (final c in candidates) c.id: c.description},
          ),
          const NoulQuestion(
            'is_command',
            'Is this a command or question addressed to Outride?',
            trueCriteria: 'The operator is speaking to Outride and '
                'wants it to do or report something.',
            falseCriteria: 'Ambient speech: talking to another person, '
                'a dog, another device, or thinking aloud.',
          ),
          const ScoreQuestion(
            'addressedness',
            'How clearly is this addressed to Outride?',
            ['ambient / not addressed', 'unclear', 'clear command'],
          ),
        ],
      );

      final response = await decider.decide(request);
      final choice = response.choice('intent');
      final noul = response.noul('is_command');
      final score = response.score('addressedness');
      if (choice == null || noul == null || score == null) {
        throw const FormatException('decider answer missing a question');
      }
      final candidate = byId[choice.choice];
      final action = candidate?.action;
      final explicit =
          action != null && jevSettingActionHasExplicitIntent(action, raw);
      final ambient =
          noul.probabilityTrue < minNoulProbability || score.score < minScore;
      final verdict = switch ((
        choice.choice == jevNoulCandidate,
        ambient,
        choice.confidence >= minChoiceProbability &&
            choice.margin >= minMargin &&
            explicit,
      )) {
        (true, _, _) => 'shadow_none_of_these',
        (_, true, _) => 'shadow_ambient',
        (_, _, true) => 'shadow_would_act',
        _ => 'shadow_below_threshold',
      };
      _emitShadow(DeciderShadowEntry(
        input: raw,
        verdict: verdict,
        choice: choice.choice,
        choiceProbability: choice.confidence,
        margin: choice.margin,
        noulProbability: noul.probabilityTrue,
        score: score.score,
        wouldNeedConfirm: candidate?.wouldNeedConfirm ?? false,
        explicitIntent: explicit,
        model: response.model,
      ));
    } catch (e) {
      // Fail-open: hub down, timeout, malformed answer, broken
      // candidate table — the operator gets the deterministic
      // reply, the log gets why.
      _emitShadow(DeciderShadowEntry(
        input: raw,
        verdict: 'fail_open',
        error: '$e',
      ));
    }
    // Shadow: the decider's opinion never becomes the reply.
    return parsed;
  }

  void _emitShadow(DeciderShadowEntry entry) {
    try {
      onShadow?.call(entry);
    } catch (_) {
      // Shadow logging never breaks the chat.
    }
  }

  @override
  String get description {
    try {
      if (!enabled()) return inner.description;
    } catch (_) {
      return inner.description;
    }
    return 'Built-in commands. Jev decider in shadow mode (log-only, '
        'never actuates).';
  }
}

/// Build the producer for a platform + config. Returns [inner]
/// unchanged (pure deterministic rules) when shadow construction
/// is off, no hub is configured, the hub URL is not local, the
/// platform is neither Windows hub nor mobile/EUD, or a mobile
/// build is pointed at loopback (that would imply a local
/// sidecar/model on the phone). That is the default on every
/// platform. Mobile never loads a model here; at most it dials
/// the Windows hub over the LAN.
ChatIntentProducer buildDeciderChatProducer({
  required ChatIntentProducer inner,
  required JevDeciderConfig config,
  required bool Function() enabled,
  DeciderShadowSink? onShadow,
  TargetPlatform? platform,
  bool isWeb = false,
}) {
  // Wired platform + config gate (jevDeciderUsableOnPlatform):
  // shadowEnabled false, no/invalid hub, loopback hub on mobile,
  // or a non-hub/non-mobile platform all return the pure rule
  // producer. The live operator toggle (enabled:) is the second
  // gate, checked per turn inside the wrapper.
  if (!jevDeciderUsableOnPlatform(
      config, platform ?? defaultTargetPlatform,
      isWeb: isWeb)) {
    return inner;
  }
  final endpoint = config.hubEndpoint!;
  return DeciderChatProducer(
    inner: inner,
    decider: HttpChatDecider(endpoint, timeout: config.timeout),
    enabled: enabled,
    onShadow: onShadow,
  );
}
