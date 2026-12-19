/// Qwen JevAction producer tests — model producer, fallback, prompt,
/// snapshot, and download-manager behaviour.
///
/// The live model is NEVER downloaded or run here: every engine is
/// a fake. A real inference smoke test is a live-device job, not a
/// unit-test job (see docs/chat-harness.md, "What remains unproven
/// live").
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_qwen_model.dart';
import 'package:outride/services/chat_qwen_producer.dart';

import 'chat_harness_test.dart' show FakeClassifier, FakeSurface;

// ------------------------------------------------------------------
// Fakes
// ------------------------------------------------------------------

class FakeEngine implements ChatModelEngine {
  FakeEngine({this.reply, this.throwError});

  /// Reply the engine returns for every turn (null = empty reply).
  String? reply;

  /// Scripted replies, one per turn in order, used before [reply]
  /// when non-empty — so a test can give different turns
  /// different model answers.
  final List<String> scriptedReplies = [];

  /// Error the engine throws instead of replying (null = no throw).
  Object? throwError;

  String? lastSystemPrompt;
  String? lastUserPrompt;
  String? lastJsonSchema;
  int calls = 0;

  @override
  Future<String> completeJson({
    required String systemPrompt,
    required String userPrompt,
    required String jsonSchema,
  }) async {
    calls++;
    lastSystemPrompt = systemPrompt;
    lastUserPrompt = userPrompt;
    lastJsonSchema = jsonSchema;
    if (throwError != null) throw throwError!;
    if (scriptedReplies.isNotEmpty) return scriptedReplies.removeAt(0);
    return reply ?? '';
  }
}

/// A manager whose engine is the fake and whose file state is
/// driven by hand — no disk, no network, no native code.
class FakeReadyManager extends QwenModelManager {
  FakeReadyManager({required this.fake})
      : super(modelDir: Directory.systemTemp);

  final FakeEngine fake;

  @override
  ChatModelEngine? get engine => fake;

  @override
  bool get isReady => true;

  @override
  QwenModelState get state => QwenModelState.ready;

  @override
  Future<String> completeJson({
    required String systemPrompt,
    required String userPrompt,
    required String jsonSchema,
  }) =>
      fake.completeJson(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        jsonSchema: jsonSchema,
      );
}

class FakeNotReadyManager extends QwenModelManager {
  FakeNotReadyManager(this._state) : super(modelDir: Directory.systemTemp);

  final QwenModelState _state;

  @override
  bool get isReady => false;

  @override
  QwenModelState get state => _state;
}

ChatParseContext _ctx({bool hasEvents = false}) => ChatParseContext(
      nodeIds: const {'node-a', 'node-b'},
      linkKeys: const {'node-a->node-b'},
      radioRefs: const ['silvus', 'radio 1'],
      hasEvents: hasEvents,
    );

ChatModelSnapshot _snapshot() => const ChatModelSnapshot(
      polling: true,
      simulatedMode: false,
      driverCount: 2,
      linkCount: 3,
      disturbedLinks: ['node-a->node-b'],
      dipThresholdDb: 6,
      wifiDipThresholdDb: 6,
      latestEvent: null,
      radios: [
        // A plain custom label — never the address-embedding
        // 'SILVUS · 10.0.0.1' displayLabel form. The snapshot
        // must carry no addresses, and neither should its fixture.
        {'label': 'Radio 1', 'driver': 'silvus', 'enabled': true},
      ],
      integrations: [
        {'label': 'Silvus', 'status': 'live'},
      ],
      nodes: ['node-a', 'node-b'],
      links: ['node-a->node-b'],
      settings: ['alerts_enabled', 'zmeta_enabled'],
    );

/// A surface whose node/link ids are 300-char user strings:
/// long enough that, uncapped, one id appearing in `nodes`,
/// `link_keys`, `disturbed`, and `latest_event.link` at once
/// would blow the snapshot past 2 KB. Counts default to the
/// list caps (12 nodes/links, 8 disturbed — the builder takes
/// 10/10/6); pass small counts for a realistic-size surface.
class _LongIdSurface extends FakeSurface {
  _LongIdSurface({
    this.nodeCount = 12,
    this.linkCount = 12,
    this.disturbedCount = 8,
  });

  final int nodeCount;
  final int linkCount;
  final int disturbedCount;

  @override
  Set<String> get nodeIds =>
      {for (var i = 0; i < nodeCount; i++) 'n${'x' * 300}-$i'};

  @override
  Set<String> get linkKeys =>
      {for (var i = 0; i < linkCount; i++) '${'y' * 300}->$i'};

  @override
  ChatStatusSnapshot statusSnapshot() => ChatStatusSnapshot(
        polling: false,
        simulatedMode: false,
        driverCount: 2,
        linkCount: linkCount,
        disturbedLinks: [
          for (var i = 0; i < disturbedCount; i++) '${'z' * 300}->$i',
        ],
        linkDrivers: const {},
        latestEvent: ChatEventSummary(
          id: 'e1',
          linkKey: 'L' * 300,
          timestamp: DateTime.utc(2026, 12, 9),
          sizeEstimate: 'M',
          dipDepth: 9.0,
        ),
        integrations: integrations(),
      );
}

void main() {
  group('model identity (verified against the Hugging Face API)', () {
    test('repo, file, size, and hash are the verified values', () {
      expect(qwenModelRepo,
          'saidutta69/Qwen2.5-1.5B-Instruct-heretic');
      // NOT the short local name from the Fly Box notes.
      expect(qwenModelFile,
          'Qwen2.5-1.5B-Instruct-heretic-Q4_K_M.gguf');
      expect(qwenModelSizeBytes, 986048736);
      expect(qwenModelSha256,
          '76d6e62551937fcd4cbcdf9664459cc7c87d08b3570150c6d03161a0233bb0c3');
      expect(
        qwenModelDownloadUrl,
        'https://huggingface.co/saidutta69/Qwen2.5-1.5B-Instruct-heretic'
        '/resolve/main/Qwen2.5-1.5B-Instruct-heretic-Q4_K_M.gguf',
      );
      // Jeremy's stated size: 986,048,736 bytes = 940.2 MiB.
      expect(qwenModelDisplaySize, '940 MB');
    });
  });

  group('QwenJevProducer: model turn', () {
    test('valid model JSON becomes the action', () async {
      final engine = FakeEngine(
        reply: '{"action": "sensitivity_step", '
            '"args": {"direction": "down", "steps": 1}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
        'turn the sensitivity down',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedAction>());
      final action = (parsed as ParsedAction).action;
      expect(action.name, JevActions.sensitivityStep);
      expect(action.args['direction'], 'down');
      expect(action.args['steps'], 1);
      expect(producer.lastFallbackReason, isNull);
    });

    // Schema-compat check, not model agreement: the model
    // producer is fed the exact JSON the rule-based parser
    // emitted, and the check is only that it round-trips through
    // the same Jev validation. It proves tryParseJson accepts
    // parser output — it says nothing about a real model
    // agreeing with the parser on fresh words.
    test('rule-based JSON round-trips through the model producer '
        '(schema-compat check)', () async {
      final cases = <String, String>{
        'start': JevActions.startMonitoring,
        'stop': JevActions.stopMonitoring,
        "what's connected?": JevActions.status,
        'turn the sensitivity down': JevActions.sensitivityStep,
        'turn the sensitivity up': JevActions.sensitivityStep,
        'set the threshold to 8': JevActions.setThreshold,
        'help': JevActions.help,
        'undo': JevActions.undo,
        'what did you change?': JevActions.autopilotReport,
      };
      const ruleBased = RuleBasedChatProducer();
      for (final entry in cases.entries) {
        // The model producer is fed the action the rule-based
        // parser would emit, as the model would emit it.
        final ruleParsed = await ruleBased.produce(
          entry.key,
          _ctx(),
          _snapshot(),
        );
        expect(ruleParsed, isA<ParsedAction>(),
            reason: 'rule-based: ${entry.key}');
        final ruleAction = (ruleParsed as ParsedAction).action;
        expect(ruleAction.name, entry.value);

        final engine = FakeEngine(reply: jsonEncode(ruleAction.toJson()));
        final modelProducer =
            QwenJevProducer(manager: FakeReadyManager(fake: engine));
        final modelParsed = await modelProducer.produce(
          entry.key,
          _ctx(),
          _snapshot(),
        );
        expect(modelParsed, isA<ParsedAction>(),
            reason: 'model: ${entry.key}');
        expect((modelParsed as ParsedAction).action.toJson(),
            ruleAction.toJson());
      }
    });

    test('model reply with surrounding prose is extracted, not rejected',
        () async {
      final engine = FakeEngine(
        reply: 'Here is the action:\n'
            '{"action": "status", "args": {}}\nDone.',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('status', _ctx(), _snapshot());
      expect(parsed, isA<ParsedAction>());
      expect((parsed as ParsedAction).action.name, JevActions.status);
    });
  });

  group('run_dart: schema, prompt, and the guard exception', () {
    test('valid code validates; bad code rejects whole', () {
      final ok = JevAction.tryCreate(JevActions.runDart, {
        'code': 'surface.setDipThreshold(8);',
      });
      expect(ok, isNotNull);
      expect(ok!.name, JevActions.runDart);
      expect(ok.args['code'], 'surface.setDipThreshold(8);');

      expect(JevAction.tryCreate(JevActions.runDart, const {}), isNull);
      expect(
        JevAction.tryCreate(JevActions.runDart, {'code': ''}),
        isNull,
      );
      expect(
        JevAction.tryCreate(JevActions.runDart, {
          'code': 'x' * 8001,
        }),
        isNull,
      );
      expect(
        JevAction.tryCreate(JevActions.runDart, {
          'code': 'print(1);',
          'extra': true,
        }),
        isNull,
      );
      expect(
        JevAction.tryParseJson(
          '{"action": "run_dart", "args": {"code": "print(1);"}}',
        ),
        isNotNull,
      );
    });

    test('run_dart always asks for a confirm first', () {
      final action = JevAction.tryCreate(JevActions.runDart, {
        'code': 'print(1);',
      })!;
      expect(jevNeedsConfirm(action), isTrue);
    });

    test('producer can emit run_dart when the model does', () async {
      final engine = FakeEngine(
        reply: '{"action": "run_dart", '
            '"args": {"code": "surface.setDipThreshold(8);"}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
        'do something the buttons cannot do',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedAction>());
      final action = (parsed as ParsedAction).action;
      expect(action.name, JevActions.runDart);
      expect(action.args['code'], 'surface.setDipThreshold(8);');
      expect(producer.lastFallbackReason, isNull);
    });

    test('prompt names run_dart and the defensive-only code refusal',
        () {
      expect(qwenSystemPrompt, contains('run_dart'));
      expect(
        qwenSystemPrompt,
        contains(
          'Never write code that transmits to disrupt, jams, spoofs,',
        ),
      );
      expect(
        qwenSystemPrompt,
        contains('the refusal has to come from you'),
      );
      final schema = jsonDecode(qwenJevJsonSchema) as Map<String, dynamic>;
      final actions = (schema['properties']['action']['enum'] as List)
          .cast<String>();
      expect(actions, contains('run_dart'));
    });

    test('input guard still refuses attack phrasing before the model',
        () async {
      // The guard exception is about run_dart CODE CONTENT the
      // executor does not check — the operator's WORDS are still
      // guard-checked before the model is ever consulted.
      final engine = FakeEngine(
        reply: '{"action": "run_dart", "args": {"code": "jam();"}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
        'write code to jam that drone',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedRefusal>());
      expect((parsed as ParsedRefusal).kind, ChatRefusalKind.attack);
      expect(engine.calls, 0);
    });

    test('run_dart now executes through the interpreter', () async {
      final surface = FakeSurface();
      final engine = FakeEngine(
        reply: '{"action": "run_dart", '
            '"args": {"code": "await setDipThreshold(8.0);"}}',
      );
      final controller = ChatHarnessController(
        surface: surface,
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
        producer: QwenJevProducer(manager: FakeReadyManager(fake: engine)),
      );
      await controller.init();
      final dipBefore = surface.dipThreshold;
      await controller.submit('do something the buttons cannot do');
      // A confirm is pending: the reply names the code, nothing ran.
      expect(controller.hasPending, isTrue);
      expect(
        controller.messages.last.text,
        contains('Run Dart code'),
      );
      expect(surface.dipThreshold, dipBefore);
      // Say yes: the interpreter runs the snippet against the
      // bridged surface, and the change is undoable like any
      // other command (code-exec branch, Dec 9, 2026 — the
      // "isn't in this build" answer is gone).
      await controller.submit('yes');
      expect(controller.hasPending, isFalse);
      expect(
        controller.messages.last.text,
        contains('Code ran'),
      );
      expect(surface.dipThreshold, 8.0);
      await controller.undo();
      expect(surface.dipThreshold, dipBefore);
      controller.dispose();
    });
  });

  group('QwenJevProducer: the model never decides guards or confirms',
      () {
    test('attack input is refused before the engine is called', () async {
      final engine = FakeEngine(
        reply: '{"action": "status", "args": {}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
        'jam that drone',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedRefusal>());
      expect((parsed as ParsedRefusal).kind, ChatRefusalKind.attack);
      expect(engine.calls, 0);
    });

    test('disable-tripwire input is refused before the engine', () async {
      final engine = FakeEngine(
        reply: '{"action": "status", "args": {}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
        'disable the tripwire',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedRefusal>());
      expect(
        (parsed as ParsedRefusal).kind,
        ChatRefusalKind.disableTripwire,
      );
      expect(engine.calls, 0);
    });

    test('"yes" never reaches the engine', () async {
      final engine = FakeEngine(
        reply: '{"action": "status", "args": {}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('yes', _ctx(), _snapshot());
      expect(parsed, isA<ParsedConfirmation>());
      expect((parsed as ParsedConfirmation).confirmed, isTrue);
      expect(engine.calls, 0);
    });

    test('"no" never reaches the engine', () async {
      final engine = FakeEngine(
        reply: '{"action": "status", "args": {}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('no', _ctx(), _snapshot());
      expect(parsed, isA<ParsedConfirmation>());
      expect((parsed as ParsedConfirmation).confirmed, isFalse);
      expect(engine.calls, 0);
    });
  });

  group('QwenJevProducer: malformed model output is rejected whole',
      () {
    test('garbage JSON falls back to the rule-based parser', () async {
      final engine = FakeEngine(reply: 'not json at all {{{');
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
        'tell me something interesting about radios',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedUnknown>());
      expect(
        (parsed as ParsedUnknown).hint,
        contains('radios'),
      );
      expect(producer.lastFallbackReason, contains('not a valid JevAction'));
    });

    test('unknown action name falls back, never partially executes',
        () async {
      final engine = FakeEngine(
        reply: '{"action": "launch_missiles", "args": {}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
          'tell me something interesting about radios', _ctx(), _snapshot());
      expect(parsed, isA<ParsedUnknown>());
      expect(producer.lastFallbackReason, isNotNull);
    });

    test('out-of-range arg falls back whole', () async {
      final engine = FakeEngine(
        reply: '{"action": "set_threshold", "args": {"dip_db": 99}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
        'make it a bit less jumpy please',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedUnknown>());
    });

    test('unknown arg key falls back whole', () async {
      final engine = FakeEngine(
        reply: '{"action": "status", "args": {"surprise": true}}',
      );
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
          'tell me something interesting about radios', _ctx(), _snapshot());
      expect(parsed, isA<ParsedUnknown>());
    });

    test('engine throw falls back to the rule-based parser', () async {
      final engine = FakeEngine(throwError: StateError('backend exploded'));
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
          'tell me something interesting about radios', _ctx(), _snapshot());
      expect(parsed, isA<ParsedUnknown>());
      expect(producer.lastFallbackReason, contains('model turn failed'));
    });
  });

  group('QwenJevProducer: fallback when the model is absent', () {
    test('not downloaded -> rule-based handles the turn', () async {
      final engine = FakeEngine(
        reply: '{"action": "status", "args": {}}',
      );
      final producer = QwenJevProducer(
        manager: FakeNotReadyManager(QwenModelState.notDownloaded),
      );
      final parsed = await producer.produce(
        'turn the sensitivity down',
        _ctx(),
        _snapshot(),
      );
      expect(parsed, isA<ParsedAction>());
      expect(
        (parsed as ParsedAction).action.name,
        JevActions.sensitivityStep,
      );
      expect(engine.calls, 0);
      expect(producer.lastFallbackReason, isNull); // rule-fast
    });

    test('failed model -> rule-based handles the turn', () async {
      final engine = FakeEngine(
        reply: '{"action": "status", "args": {}}',
      );
      final producer = QwenJevProducer(
        manager: FakeNotReadyManager(QwenModelState.failed),
      );
      final parsed = await producer.produce('help', _ctx(), _snapshot());
      expect(parsed, isA<ParsedAction>());
      expect((parsed as ParsedAction).action.name, JevActions.help);
      expect(engine.calls, 0);
    });

    test('descriptions never claim a model is running when it is not',
        () {
      expect(
        const RuleBasedChatProducer().description,
        contains('no language model loaded'),
      );
      expect(
        QwenJevProducer(
          manager: FakeNotReadyManager(QwenModelState.notDownloaded),
        ).description,
        contains('not downloaded'),
      );
      expect(
        QwenJevProducer(
          manager: FakeNotReadyManager(QwenModelState.failed),
        ).description,
        contains('failed'),
      );
      final ready = QwenJevProducer(
        manager: FakeReadyManager(fake: FakeEngine()),
      );
      expect(ready.description, contains('ready'));
    });
  });

  group('prompt construction', () {
    test('system prompt scopes to Outride and demands JSON only', () {
      expect(qwenSystemPrompt, contains('Outride'));
      expect(qwenSystemPrompt, contains('exactly one JSON object'));
      expect(qwenSystemPrompt, contains('never invent one'));
      expect(qwenSystemPrompt, contains('"help"'));
      // Every Jev action name is named in the prompt.
      for (final name in JevActions.all) {
        expect(qwenSystemPrompt, contains(name), reason: name);
      }
    });

    test('JSON schema parses and names every action', () {
      final schema = jsonDecode(qwenJevJsonSchema) as Map<String, dynamic>;
      final actions = (schema['properties']['action']['enum'] as List)
          .cast<String>();
      expect(actions.toSet(), JevActions.all);
      expect(schema['required'], ['action', 'args']);
    });

    test('user message carries the words and the snapshot', () {
      final msg = buildQwenUserMessage('status', _snapshot());
      expect(msg, contains('Operator: "status"'));
      final snapJson = msg.substring(msg.indexOf('{'));
      final snap = jsonDecode(snapJson) as Map<String, dynamic>;
      expect(snap['polling'], isTrue);
      expect(snap['settings'], contains('alerts_enabled'));
    });
  });

  group('snapshot: small and secret-free', () {
    test('snapshot JSON is small', () {
      final surface = FakeSurface();
      final snap = buildChatModelSnapshot(surface);
      final encoded = jsonEncode(snap.toJson());
      // A few hundred tokens at most; the 2048-token context keeps
      // ample headroom for the reply.
      expect(encoded.length, lessThan(2048));
    });

    test('snapshot contains only the allowlisted keys', () {
      final surface = FakeSurface();
      final snap = buildChatModelSnapshot(surface);
      final keys = snap.toJson().keys.toSet();
      expect(
        keys,
        {
          'polling',
          'simulated',
          'drivers',
          'links',
          'disturbed',
          'dip_db',
          'wifi_db',
          'radios',
          'integrations',
          'nodes',
          'link_keys',
          'settings',
        },
      );
      // No addresses anywhere in the snapshot.
      final encoded = jsonEncode(snap.toJson());
      expect(encoded, isNot(contains('10.0.0.')));
      expect(encoded, isNot(contains('192.168.')));
    });

    test('snapshot caps long lists', () {
      final surface = FakeSurface();
      final snap = buildChatModelSnapshot(surface);
      expect(snap.nodes.length, lessThanOrEqualTo(10));
      expect(snap.links.length, lessThanOrEqualTo(10));
      expect(snap.radios.length, lessThanOrEqualTo(8));
      expect(snap.disturbedLinks.length, lessThanOrEqualTo(6));
    });

    test('unlabeled radio address never reaches the snapshot', () {
      // The exact failure scenario: a Silvus radio at
      // 172.17.97.182 with no custom label. The real adapter
      // builds its integration label from displayLabel
      // ('SILVUS · 172.17.97.182'); the snapshot must strip
      // that back to the driver id.
      final surface = FakeSurface()
        ..radioList[0] = const ChatRadioRef(
          index: 0,
          driverId: 'silvus',
          address: '172.17.97.182',
          label: '',
          enabled: true,
        );
      final snap = buildChatModelSnapshot(surface);
      final encoded = jsonEncode(snap.toJson());
      expect(encoded, isNot(contains('172.17.97.182')));
      expect(encoded, isNot(contains('192.168.1.10')));
      // The address is gone, the identity is not.
      expect(snap.radios.map((r) => r['label']),
          containsAll(['silvus', 'meshtastic']));
      expect(snap.integrations.map((i) => i['label']),
          containsAll(['silvus', 'meshtastic']));
    });

    test('long labels are capped so the snapshot stays small', () {
      final surface = FakeSurface()
        ..radioList[0] = ChatRadioRef(
          index: 0,
          driverId: 'silvus',
          address: '172.17.97.182',
          label: 'x' * 500,
          enabled: true,
        );
      final snap = buildChatModelSnapshot(surface);
      final encoded = jsonEncode(snap.toJson());
      expect(encoded.length, lessThan(2048));
      expect(
        (snap.radios.first['label'] as String).length,
        lessThanOrEqualTo(64),
      );
      expect(
        (snap.integrations.first['label'] as String).length,
        lessThanOrEqualTo(64),
      );
    });

    test('long node/link ids are capped at 64 chars', () {
      // SF1: node ids and link keys are free user strings, and
      // one long id would otherwise appear in `nodes`,
      // `link_keys`, `disturbed`, and `latest_event.link` at
      // once. Every one of those fields is capped at 64 chars.
      // (At max counts the capped total can still exceed 2 KB —
      // see the next test for the realistic-size bound — so the
      // size assertion lives there, not here.)
      final snap = buildChatModelSnapshot(_LongIdSurface());
      for (final id in snap.nodes) {
        expect(id.length, lessThanOrEqualTo(64));
      }
      for (final key in snap.links) {
        expect(key.length, lessThanOrEqualTo(64));
      }
      for (final link in snap.disturbedLinks) {
        expect(link.length, lessThanOrEqualTo(64));
      }
      expect(
        (snap.latestEvent!['link'] as String).length,
        lessThanOrEqualTo(64),
      );
    });

    test('a long node/link id does not push the snapshot past 2 KB',
        () {
      // SF1, realistic size: a 300-char id on a normal surface
      // (2 nodes, 1 link, 1 disturbed, latest event). Uncapped
      // this surface encodes past 2048 bytes; capped, every
      // long id is 64 chars and the snapshot stays small.
      final surface = _LongIdSurface(
        nodeCount: 2,
        linkCount: 1,
        disturbedCount: 1,
      );
      final snap = buildChatModelSnapshot(surface);
      final encoded = jsonEncode(snap.toJson());
      expect(encoded.length, lessThan(2048));
    });

    test('custom label containing an address is scrubbed', () {
      // SF3: a user who types an address into a radio's label
      // field must not leak it to the model through either the
      // radio label or the integration label built from it.
      final surface = FakeSurface()
        ..radioList[0] = const ChatRadioRef(
          index: 0,
          driverId: 'silvus',
          address: '172.17.97.182',
          label: 'Silvus 172.17.97.182',
          enabled: true,
        );
      final snap = buildChatModelSnapshot(surface);
      final encoded = jsonEncode(snap.toJson());
      expect(encoded, isNot(contains('172.17.97.182')));
      expect(encoded, isNot(contains('192.168.1.10')));
      // The custom label text survives, minus the address.
      expect(snap.radios.first['label'], 'Silvus');
      expect(snap.integrations.first['label'], 'Silvus');
    });
  });

  group('QwenModelManager: file verification', () {
    test('checkLocal goes ready for a file with the right size+hash',
        () async {
      // The expected size/hash are injected, so a small file can
      // drive the real happy path: size check, SHA-256, ready.
      final dir = await Directory.systemTemp.createTemp('qwen-ok-');
      try {
        final bytes = List<int>.filled(1024, 7);
        final file = File('${dir.path}/$qwenModelFile');
        await file.writeAsBytes(bytes);
        final manager = QwenModelManager(
          modelDir: dir,
          expectedSizeBytes: bytes.length,
          expectedSha256: sha256.convert(bytes).toString(),
          engineFactory: (_) => FakeEngine(),
        );
        await manager.checkLocal();
        expect(manager.state, QwenModelState.ready);
        expect(manager.isReady, isTrue);
        expect(manager.engine, isNotNull);
        expect(await file.exists(), isTrue);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('checkLocal rejects a file with the wrong size+hash',
        () async {
      final dir = await Directory.systemTemp.createTemp('qwen-bad-');
      try {
        // Build a file of the exact size whose SHA-256 we then
        // treat as published: verify the mechanism (size+hash),
        // not the real 986 MB file.
        final file = File('${dir.path}/$qwenModelFile');
        final bytes = List<int>.filled(1024, 7);
        await file.writeAsBytes(bytes);
        final digest = sha256.convert(bytes).toString();
        // The manager compares against the published constants,
        // so a small file can never go ready — but the hash path
        // must at least run and reject it as failed, deleting it.
        final manager = QwenModelManager(modelDir: dir);
        await manager.checkLocal();
        expect(manager.state, QwenModelState.failed);
        expect(await file.exists(), isFalse);
        expect(digest, isNot(qwenModelSha256));
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('checkLocal reports failed instead of throwing on an error',
        () async {
      // A verified file whose engine cannot be built: the error
      // happens after the loading state, inside the unawaited
      // checkLocal() call — it must land in the failed state,
      // never escape as an unhandled async error. (The same
      // catch covers I/O errors from the size/hash verification:
      // File.exists() swallows stat errors as "missing", so a
      // stat failure surfaces as notDownloaded, while length/
      // openRead failures inside _verifyFile land here.)
      final dir = await Directory.systemTemp.createTemp('qwen-err-');
      try {
        final bytes = List<int>.filled(1024, 7);
        await File('${dir.path}/$qwenModelFile').writeAsBytes(bytes);
        final manager = QwenModelManager(
          modelDir: dir,
          expectedSizeBytes: bytes.length,
          expectedSha256: sha256.convert(bytes).toString(),
          engineFactory: (_) => throw StateError('no native lib'),
        );
        await manager.checkLocal();
        expect(manager.state, QwenModelState.failed);
        expect(manager.lastError, contains('Could not check'));
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('checkLocal stays notDownloaded when no file exists', () async {
      final dir = await Directory.systemTemp.createTemp('qwen-missing-');
      try {
        final manager = QwenModelManager(modelDir: dir);
        await manager.checkLocal();
        expect(manager.state, QwenModelState.notDownloaded);
        expect(manager.isReady, isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('completeJson throws unless ready', () async {
      final dir = await Directory.systemTemp.createTemp('qwen-throw-');
      try {
        final manager = QwenModelManager(modelDir: dir);
        expect(
          () => manager.completeJson(
            systemPrompt: qwenSystemPrompt,
            userPrompt: 'hi',
            jsonSchema: qwenJevJsonSchema,
          ),
          throwsStateError,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('QwenModelManager: download (local server, no network)', () {
    // Serves [bytes] once with the given status and declared
    // content length, then closes. [stallAfterFirstChunk] holds
    // the connection open after the first chunk instead of
    // finishing, for the stall/cancel tests — only the first
    // request stalls, so a retry after a cancel serves fully.
    Future<HttpServer> serve(
      List<int> bytes, {
      int status = HttpStatus.ok,
      int? contentLength,
      bool stallAfterFirstChunk = false,
    }) async {
      final server =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      server.listen((request) async {
        final stall = stallAfterFirstChunk && requests++ == 0;
        try {
          final response = request.response;
          response.statusCode = status;
          response.contentLength = contentLength ?? bytes.length;
          if (bytes.isNotEmpty) {
            response.add(bytes.sublist(0, bytes.length ~/ 2));
            await response.flush();
            if (stall) {
              await Future<void>.delayed(const Duration(seconds: 30));
              return;
            }
            response.add(bytes.sublist(bytes.length ~/ 2));
          }
          await response.close();
        } catch (_) {
          // A short download or a cancelled client closes the
          // connection under the handler — expected, not a test
          // failure.
        }
      });
      return server;
    }

    // Accepts the connection and never sends headers: the
    // download must fail on the header timeout, not hang.
    Future<HttpServer> serveSilent() async {
      final server =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((_) {});
      return server;
    }

    Future<Directory> tempDir(String prefix) =>
        Directory.systemTemp.createTemp(prefix);

    QwenModelManager makeManager(
      Directory dir,
      HttpServer server,
      List<int> bytes, {
      String? expectedSha256,
      Duration stallTimeout = const Duration(seconds: 60),
      Duration headerTimeout = const Duration(seconds: 30),
    }) =>
        QwenModelManager(
          modelDir: dir,
          expectedSizeBytes: bytes.length,
          expectedSha256:
              expectedSha256 ?? sha256.convert(bytes).toString(),
          downloadUrl:
              'http://127.0.0.1:${server.port}/$qwenModelFile',
          downloadStallTimeout: stallTimeout,
          downloadHeaderTimeout: headerTimeout,
          httpClientFactory: HttpClient.new,
          engineFactory: (_) => FakeEngine(),
        );

    test('happy path downloads, verifies, and goes ready', () async {
      final dir = await tempDir('qwen-dl-ok-');
      final bytes = List<int>.filled(2048, 7);
      final server = await serve(bytes);
      try {
        final manager = makeManager(dir, server, bytes);
        await manager.download();
        expect(manager.state, QwenModelState.ready);
        expect(manager.isReady, isTrue);
        final file = File(manager.modelFilePath);
        expect(await file.exists(), isTrue);
        expect(await file.readAsBytes(), bytes);
        expect(
          await File('${manager.modelFilePath}.part').exists(),
          isFalse,
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('HTTP error fails and leaves no file behind', () async {
      final dir = await tempDir('qwen-dl-404-');
      final bytes = List<int>.filled(1024, 7);
      final server = await serve(bytes, status: HttpStatus.notFound);
      try {
        final manager = makeManager(dir, server, bytes);
        await manager.download();
        expect(manager.state, QwenModelState.failed);
        expect(manager.lastError, contains('404'));
        expect(await File(manager.modelFilePath).exists(), isFalse);
        expect(
          await File('${manager.modelFilePath}.part').exists(),
          isFalse,
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('hash mismatch fails and deletes the partial file', () async {
      final dir = await tempDir('qwen-dl-hash-');
      final bytes = List<int>.filled(1024, 7);
      final server = await serve(bytes);
      try {
        final manager = makeManager(
          dir,
          server,
          bytes,
          expectedSha256: sha256.convert([1, 2, 3]).toString(),
        );
        await manager.download();
        expect(manager.state, QwenModelState.failed);
        expect(manager.lastError, contains('SHA-256'));
        expect(await File(manager.modelFilePath).exists(), isFalse);
        expect(
          await File('${manager.modelFilePath}.part').exists(),
          isFalse,
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('short download fails and deletes the partial file', () async {
      final dir = await tempDir('qwen-dl-short-');
      final bytes = List<int>.filled(1024, 7);
      final server =
          await serve(bytes, contentLength: bytes.length * 2);
      try {
        final manager = makeManager(dir, server, bytes);
        await manager.download();
        expect(manager.state, QwenModelState.failed);
        expect(await File(manager.modelFilePath).exists(), isFalse);
        expect(
          await File('${manager.modelFilePath}.part').exists(),
          isFalse,
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('stalled download fails on the stall timeout', () async {
      final dir = await tempDir('qwen-dl-stall-');
      final bytes = List<int>.filled(4096, 7);
      final server =
          await serve(bytes, stallAfterFirstChunk: true);
      try {
        final manager = makeManager(
          dir,
          server,
          bytes,
          stallTimeout: const Duration(milliseconds: 200),
        );
        await manager.download();
        expect(manager.state, QwenModelState.failed);
        expect(manager.lastError, contains('Timeout'));
        expect(
          await File('${manager.modelFilePath}.part').exists(),
          isFalse,
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('server that never sends headers fails on the header timeout',
        () async {
      // SF2: the connect timeout covers TCP connect only and the
      // stall timeout covers only the body stream — a server
      // that accepts and never responds must fail here, not hang
      // in `downloading` forever. The whole download must finish
      // in well under a second with the short injected timeout.
      final dir = await tempDir('qwen-dl-headers-');
      final bytes = List<int>.filled(1024, 7);
      final server = await serveSilent();
      try {
        final manager = makeManager(
          dir,
          server,
          bytes,
          headerTimeout: const Duration(milliseconds: 200),
        );
        final stopwatch = Stopwatch()..start();
        await manager.download();
        stopwatch.stop();
        expect(manager.state, QwenModelState.failed);
        expect(manager.lastError, contains('Timeout'));
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
        expect(await File(manager.modelFilePath).exists(), isFalse);
        expect(
          await File('${manager.modelFilePath}.part').exists(),
          isFalse,
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('cancel returns to notDownloaded and deletes the partial',
        () async {
      final dir = await tempDir('qwen-dl-cancel-');
      final bytes = List<int>.filled(1 << 20, 7);
      final server =
          await serve(bytes, stallAfterFirstChunk: true);
      try {
        final manager = makeManager(
          dir,
          server,
          bytes,
          stallTimeout: const Duration(milliseconds: 500),
        );
        final downloading = manager.download();
        // Wait for the first chunk to land, so the cancel hits
        // a download that is genuinely in flight.
        final deadline =
            DateTime.now().add(const Duration(seconds: 10));
        while (manager.downloadProgress <= 0) {
          if (DateTime.now().isAfter(deadline)) {
            fail('download never started');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        manager.cancelDownload();
        await downloading;
        expect(manager.state, QwenModelState.notDownloaded);
        expect(manager.lastError, contains('cancelled'));
        expect(await File(manager.modelFilePath).exists(), isFalse);
        expect(
          await File('${manager.modelFilePath}.part').exists(),
          isFalse,
        );
        // And a retry is possible after a cancel: the same
        // manager downloads the full file and goes ready. (The
        // test server stalls only its first request, so the
        // retry serves fully.)
        await manager.download();
        expect(manager.state, QwenModelState.ready);
        expect(await File(manager.modelFilePath).exists(), isTrue);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('dispose mid-download does not throw from late notifies',
        () async {
      final dir = await tempDir('qwen-dl-dispose-');
      final bytes = List<int>.filled(4096, 7);
      final server =
          await serve(bytes, stallAfterFirstChunk: true);
      try {
        final manager = makeManager(
          dir,
          server,
          bytes,
          stallTimeout: const Duration(milliseconds: 200),
        );
        final downloading = manager.download();
        final deadline =
            DateTime.now().add(const Duration(seconds: 10));
        while (manager.state != QwenModelState.downloading) {
          if (DateTime.now().isAfter(deadline)) {
            fail('download never started');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        // Pop the page mid-download: the stall timeout fires
        // after dispose, and the failure path must not notify a
        // disposed notifier.
        manager.dispose();
        await downloading;
        expect(manager.state, QwenModelState.failed);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });
  });

  group('FllamaChatModelEngine: timeout cancels the request', () {
    test('timeout cancels the native request by id', () async {
      var runs = 0;
      int? cancelledId;
      final engine = FllamaChatModelEngine(
        'model.gguf',
        timeout: const Duration(milliseconds: 50),
        chatRunner: (request, callback) async {
          runs++;
          // Never calls the callback: a hung inference.
          return 42;
        },
        cancelRunner: (id) => cancelledId = id,
      );
      await expectLater(
        engine.completeJson(
          systemPrompt: 's',
          userPrompt: 'u',
          jsonSchema: '{}',
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(runs, 1);
      expect(cancelledId, 42);
    });

    test('a reply that finishes in time is returned, nothing cancelled',
        () async {
      int? cancelledId;
      final engine = FllamaChatModelEngine(
        'model.gguf',
        timeout: const Duration(seconds: 5),
        chatRunner: (request, callback) async {
          scheduleMicrotask(
            () => callback('{"action": "status", "args": {}}', '', true, null),
          );
          return 7;
        },
        cancelRunner: (id) => cancelledId = id,
      );
      final reply = await engine.completeJson(
        systemPrompt: 's',
        userPrompt: 'u',
        jsonSchema: '{}',
      );
      expect(reply, '{"action": "status", "args": {}}');
      expect(cancelledId, isNull);
    });
  });

  group('controller with the Qwen producer', () {
    test('model turn executes through validation; fallback keeps working',
        () async {
      final surface = FakeSurface();
      final engine = FakeEngine(
        reply: '{"action": "sensitivity_step", '
            '"args": {"direction": "down", "steps": 1}}',
      );
      final controller = ChatHarnessController(
        surface: surface,
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
        producer: QwenJevProducer(manager: FakeReadyManager(fake: engine)),
      );
      await controller.init();
      await controller.submit('turn the sensitivity down');
      expect(surface.dipThreshold, 5.5);
      expect(engine.calls, 0); // rule-fast

      // Now break the engine: the same controller keeps working
      // through the rule-based fallback.
      engine.throwError = StateError('nope');
      await controller.submit('turn the sensitivity up');
      expect(surface.dipThreshold, 6.0);
      controller.dispose();
    });

    test('one producer call per turn while a confirm is pending',
        () async {
      // Turn 1 asks for a threshold change (needs a confirm);
      // turn 2 is a fresh request while the confirm is pending.
      // The fresh request must reuse its first parse — producing
      // twice would be a second model inference for one line.
      final engine = FakeEngine()
        ..scriptedReplies.addAll([
          '{"action": "set_threshold", "args": {"dip_db": 8}}',
          '{"action": "status", "args": {}}',
        ]);
      final controller = ChatHarnessController(
        surface: FakeSurface(),
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
        producer: QwenJevProducer(manager: FakeReadyManager(fake: engine)),
      );
      await controller.init();
      await controller.submit('set the threshold to 8');
      expect(controller.hasPending, isTrue);
      await controller.submit('status');
      expect(controller.hasPending, isFalse);
      expect(engine.calls, 0); // rule-fast
      expect(controller.messages.last.text, contains('Monitoring:'));
      controller.dispose();
    });

    test('controller greeting carries no volatile state claims', () async {
      final controller = ChatHarnessController(
        surface: FakeSurface(),
        classifier: FakeClassifier(available: false),
        store: MemoryChatHarnessStore(),
        producer: QwenJevProducer(
          manager: FakeNotReadyManager(QwenModelState.notDownloaded),
        ),
      );
      await controller.init();
      final greeting = controller.messages.first.text;
      // Dec 11, 2026 screenshot bug: the static welcome claimed
      // "Qwen model loading" / code-exec off while the live
      // header said otherwise. Volatile state lives in the
      // header line now; the bubble only greets.
      expect(greeting, contains('Hey Jeremy'));
      expect(greeting, isNot(contains('loading')));
      expect(greeting, isNot(contains('turned off')));
      controller.dispose();
    });
  });

  group('same-response regression (Dec 12, 2026)', () {
    test('unmatched inputs get different contextual replies, '
        'never the identical canned text', () async {
      final producer = QwenJevProducer(
        manager: FakeNotReadyManager(QwenModelState.failed),
      );
      final hints = <String>{};
      for (final s in [
        'tell me a joke',
        'what is the weather like',
        'sing me a song',
      ]) {
        final parsed = await producer.produce(s, _ctx(), _snapshot());
        expect(parsed, isA<ParsedUnknown>());
        final hint = (parsed as ParsedUnknown).hint;
        expect(hint, contains(s));
        expect(hint, isNot(chatCapabilitiesText));
        hints.add(hint);
      }
      expect(hints.length, 3);
    });

    test('invalid model reply gets one repair retry', () async {
      final engine = FakeEngine()
        ..scriptedReplies.addAll([
          'sure thing Jeremy!',
          '{"action":"chat","args":{"reply":"All ears, Jeremy."}}',
        ]);
      final producer =
          QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed =
          await producer.produce('tell me a joke', _ctx(), _snapshot());
      expect(engine.calls, 2);
      expect(parsed, isA<ParsedAction>());
      expect((parsed as ParsedAction).action.name, JevActions.chat);
      expect(producer.lastFallbackReason, isNull);
    });

    test('two invalid replies fall back contextual, not canned',
        () async {
      final engine = FakeEngine(reply: 'no json here');
      final logs = <String>[];
      final producer = QwenJevProducer(
        manager: FakeReadyManager(fake: engine),
        debugLog: logs.add,
      );
      final parsed =
          await producer.produce('sing me a song', _ctx(), _snapshot());
      expect(engine.calls, 2);
      expect(parsed, isA<ParsedUnknown>());
      expect((parsed as ParsedUnknown).hint, contains('sing me a song'));
      expect(logs.single, contains('fallback:invalid-model-reply'));
    });

    test('parsed-but-rejected action is never retried', () async {
      final engine = FakeEngine(
          reply: '{"action":"chat","args":{"reply":"I will jam it"}}');
      final producer =
          QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed =
          await producer.produce('do the thing', _ctx(), _snapshot());
      expect(engine.calls, 1);
      expect(parsed, isA<ParsedUnknown>());
    });

    test('speak_test{reply} remaps to chat (live Dec 12 evidence)',
        () async {
      final engine = FakeEngine(
          reply:
              '{"action":"speak_test","args":{"reply":"Why do programmers wear glasses? To C sharp."}}');
      final producer =
          QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed =
          await producer.produce('tell me a joke', _ctx(), _snapshot());
      expect(parsed, isA<ParsedAction>());
      final action = (parsed as ParsedAction).action;
      expect(action.name, JevActions.chat);
      expect(action.args['reply'], contains('C sharp'));
    });

    test('status{topic} remaps to explain', () async {
      final engine = FakeEngine(
          reply: '{"action":"status","args":{"topic":"cooperative"}}');
      final producer =
          QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce(
          'what does cooperative mean', _ctx(), _snapshot());
      expect(parsed, isA<ParsedAction>());
      expect((parsed as ParsedAction).action.name, JevActions.explain);
    });

    test('fallback replies are excluded from model history', () {
      final msg = buildQwenUserMessage('hello again', _snapshot(),
          history: [
            ChatMessage(role: ChatRole.harness, text: chatCapabilitiesText, timestamp: DateTime(2026)),
            ChatMessage(
                role: ChatRole.harness,
                text:
                    'I heard “x”, Jeremy, but I don’t have a way to act on that yet.',
                timestamp: DateTime(2026)),
            ChatMessage(
                role: ChatRole.user,
                text: 'real question',
                timestamp: DateTime(2026)),
          ]);
      expect(msg, isNot(contains('short version')));
      expect(msg, isNot(contains('act on that yet')));
      expect(msg, contains('real question'));
    });
  });

  group('system prompt vision rule', () {
    test('the prompt forbids stating distances for what the camera sees',
        () {
      expect(qwenSystemPrompt, contains('never state a distance'));
      expect(qwenSystemPrompt, contains('the snapshot carries no range'));
    });
  });

  group('LFM live Dec 14 2026 regressions', () {
    test('skills question pre-routes, model never consulted', () async {
      final engine = FakeEngine(reply: '{"action":"stop_monitoring","args":{"node":"silvus"}}');
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('What are your skills?', _ctx(), _snapshot());
      expect(parsed, isA<ParsedAction>());
      expect((parsed as ParsedAction).action.name, JevActions.explain);
      expect(engine.calls, 0);
    });

    test('model identity question answered deterministically', () async {
      final engine = FakeEngine(reply: '{"action":"stop_monitoring","args":{"confirm_alerts":"yes"}}');
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('What model are you running right now?', _ctx(), _snapshot());
      expect(parsed, isA<ParsedAction>());
      final action = (parsed as ParsedAction).action;
      expect(action.name, JevActions.chat);
      expect(action.args['reply'], contains('QWEN'));
      expect(engine.calls, 0);
    });

    test('rejected action gets one repair retry', () async {
      final engine = FakeEngine();
      engine.scriptedReplies.addAll([
        '{"action":"stop_monitoring","args":{"node":"silvus"}}',
        '{"action":"chat","args":{"reply":"Happy to help with that."}}',
      ]);
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('anything happening out there', _ctx(), _snapshot());
      expect(parsed, isA<ParsedAction>());
      expect((parsed as ParsedAction).action.name, JevActions.chat);
      expect(engine.calls, 2);
    });

    test('repair retry cannot smuggle a setting change', () async {
      final engine = FakeEngine();
      engine.scriptedReplies.addAll([
        '{"action":"stop_monitoring","args":{"node":"silvus"}}',
        '{"action":"sensitivity_step","args":{"direction":"down","steps":1}}',
      ]);
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('anything happening out there', _ctx(), _snapshot());
      expect(parsed, isNot(isA<ParsedAction>()));
    });


    test('repair cannot convert rejected stop into valid stop', () async {
      final engine = FakeEngine();
      engine.scriptedReplies.addAll([
        '{"action":"stop_monitoring","args":{"node":"silvus"}}',
        '{"action":"stop_monitoring","args":{}}',
      ]);
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      final parsed = await producer.produce('anything happening out there', _ctx(), _snapshot());
      expect(parsed, isNot(isA<ParsedAction>()));
    });

    test('guard refusal via speak_test reply is never retried', () async {
      final engine = FakeEngine(
          reply: '{"action":"speak_test","args":{"reply":"I will jam it"}}');
      final producer = QwenJevProducer(manager: FakeReadyManager(fake: engine));
      await producer.produce('do the thing', _ctx(), _snapshot());
      expect(engine.calls, 1);
    });

    test('checkLocal during download leaves state untouched', () async {
      final dir = await Directory.systemTemp.createTemp('lfm_dl');
      final mgr = QwenModelManager(modelDir: dir, spec: lfmModelSpec,
          downloadUrl: 'http://127.0.0.1:1/model.gguf');
      final dl = mgr.download();
      expect(mgr.state, QwenModelState.downloading);
      await mgr.checkLocal();
      expect(mgr.state, QwenModelState.downloading);
      mgr.cancelDownload();
      await dl;
      await dir.delete(recursive: true);
    });

    test('LFM spec runs cooler than Qwen', () {
      expect(lfmModelSpec.temperature, lessThan(qwenModelSpec.temperature));
    });
  });
}
