/// Jev decider shadow trial: rule-first, shadow-only, fail-open.
///
/// The load-bearing assertions: the decider NEVER actuates (even
/// at 99% confidence), guards/confirmations/known commands never
/// reach it, ambient speech is scored but never acted on, and
/// run_dart / chat / secret / trust settings are never offered.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_decider.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_harness_store.dart';

const _ctx = ChatParseContext(
    nodeIds: {}, linkKeys: {}, radioRefs: [], hasEvents: false);

ChatModelSnapshot _snap() => const ChatModelSnapshot(
      polling: true,
      simulatedMode: false,
      driverCount: 1,
      linkCount: 2,
      disturbedLinks: [],
      dipThresholdDb: 6,
      wifiDipThresholdDb: 6,
      latestEvent: null,
      radios: [],
      integrations: [],
      nodes: [],
      links: [],
      settings: [],
    );

/// Fake decider returning a canned verdict; records requests.
class FakeDecider implements ChatDecider {
  FakeDecider({
    this.choice = 'status',
    this.choiceProb = 0.99,
    this.noul = 0.99,
    this.score = 2.0,
    this.throws = false,
  });
  final String choice;
  final double choiceProb;
  final double noul;
  final double score;
  final bool throws;
  int calls = 0;
  DeciderRequest? lastRequest;

  @override
  Future<DeciderResponse> decide(DeciderRequest request) async {
    calls++;
    lastRequest = request;
    if (throws) throw StateError('hub down');
    final q = request.questions.whereType<ChoiceQuestion>().single;
    final rest = (1 - choiceProb) / (q.criteria.length - 1);
    return DeciderResponse({
      'intent': ChoiceAnswer(choice, {
        for (final k in q.criteria.keys) k: k == choice ? choiceProb : rest,
      }),
      'is_command': NoulAnswer(noul),
      'addressedness': ScoreAnswer(score, const {'0': 0, '1': 0, '2': 1}),
    }, model: 'fake-head');
  }

  @override
  String get description => 'fake';
}

DeciderChatProducer _producer(FakeDecider fake, List<DeciderShadowEntry> log,
        {bool enabled = true}) =>
    DeciderChatProducer(
      inner: const RuleBasedChatProducer(),
      decider: fake,
      enabled: () => enabled,
      onShadow: log.add,
    );

void main() {
  group('shadow mode never actuates', () {
    test('high-confidence choice still returns ParsedUnknown', () async {
      final fake = FakeDecider(choice: 'stop_monitoring');
      final log = <DeciderShadowEntry>[];
      final r = await _producer(fake, log)
          .produce('could you wind things down for me', _ctx, _snap());
      expect(r, isA<ParsedUnknown>());
      expect(fake.calls, 1);
      expect(log.single.verdict, 'shadow_would_act');
      expect(log.single.wouldExecute, isFalse);
      // Confirm-first preserved in the audit record.
      expect(log.single.wouldNeedConfirm, isTrue);
      expect(log.single.margin, greaterThan(0.9));
    });

    test('disabled (default) never calls the decider', () async {
      final fake = FakeDecider();
      final log = <DeciderShadowEntry>[];
      final r = await _producer(fake, log, enabled: false)
          .produce('blorp the widget please', _ctx, _snap());
      expect(r, isA<ParsedUnknown>());
      expect(fake.calls, 0);
      expect(log, isEmpty);
      expect(const JevDeciderConfig().shadowEnabled, isFalse);
      expect(const JevDeciderConfig().hubUrl, isNull);
      expect(const JevDeciderConfig().usable, isFalse);
    });

    test('decider failure fails open to the rule reply', () async {
      final fake = FakeDecider(throws: true);
      final log = <DeciderShadowEntry>[];
      final r = await _producer(fake, log)
          .produce('blorp the widget please', _ctx, _snap());
      expect(r, isA<ParsedUnknown>());
      expect(log.single.verdict, 'fail_open');
      expect(log.single.wouldExecute, isFalse);
    });
  });

  group('pre-rules: decider only sees ParsedUnknown', () {
    test('hard-guard refusal never reaches the decider', () async {
      final fake = FakeDecider();
      final r =
          await _producer(fake, []).produce('jam that drone', _ctx, _snap());
      expect(r, isA<ParsedRefusal>());
      expect(fake.calls, 0);
    });

    test('known command never reaches the decider', () async {
      final fake = FakeDecider();
      final r =
          await _producer(fake, []).produce('start monitoring', _ctx, _snap());
      expect(r, isA<ParsedAction>());
      expect(fake.calls, 0);
    });

    test('confirmation never reaches the decider', () async {
      final fake = FakeDecider();
      final r = await _producer(fake, []).produce('yes', _ctx, _snap());
      expect(r, isA<ParsedConfirmation>());
      expect(fake.calls, 0);
    });
  });

  group('ambient / noul / low score', () {
    test('low noul = ambient, logged, never acted on', () async {
      final fake =
          FakeDecider(choice: 'sensitivity_down', noul: 0.05, score: 0.1);
      final log = <DeciderShadowEntry>[];
      final r = await _producer(fake, log).produce(
          'cooper buddy the sensitivity of this chili is too much',
          _ctx,
          _snap());
      expect(r, isA<ParsedUnknown>());
      expect(log.single.verdict, 'shadow_ambient');
      expect(log.single.noulProbability, 0.05);
    });

    test('none_of_these choice is its own verdict', () async {
      final fake = FakeDecider(choice: jevNoulCandidate);
      final log = <DeciderShadowEntry>[];
      await _producer(fake, log)
          .produce('what is the weather like', _ctx, _snap());
      expect(log.single.verdict, 'shadow_none_of_these');
    });

    test('low choice probability / margin = below threshold', () async {
      final fake = FakeDecider(choiceProb: 0.30);
      final log = <DeciderShadowEntry>[];
      await _producer(fake, log)
          .produce('hmm the thing with the links', _ctx, _snap());
      expect(log.single.verdict, 'shadow_below_threshold');
      expect(log.single.choiceProbability, closeTo(0.30, 0.01));
    });
  });

  group('candidate exclusions', () {
    test('no run_dart, no chat, no secret/trust/simulated settings', () {
      // Name every excluded family in the input; none may appear.
      final cands = jevDeciderCandidates(
          'turn trusted sources arcgis api key simulated mode '
          'zerotier friendly serials radio ip subnet on');
      for (final c in cands) {
        expect(c.action?.name, isNot(JevActions.runDart));
        expect(c.action?.name, isNot(JevActions.chat));
        if (c.action?.name == JevActions.setSetting) {
          expect(jevDeciderExcludedSettings.contains(c.action!.args['setting']),
              isFalse,
              reason: '${c.id} must never be offered');
        }
      }
    });

    test('setting candidates only when named; bool only', () {
      final unnamed = jevDeciderCandidates('make it quieter somehow');
      expect(unnamed.where((c) => c.action?.name == JevActions.setSetting),
          isEmpty);
      final named = jevDeciderCandidates('kill the fetch voice thing');
      final settings =
          named.where((c) => c.action?.name == JevActions.setSetting).toList();
      expect(settings, isNotEmpty);
      for (final c in settings) {
        final key = c.action!.args['setting'] as String;
        expect(chatSettingSpecs[key]!.type, 'bool');
        expect(c.wouldNeedConfirm, isTrue,
            reason: 'persisted setting change asks first');
      }
    });

    test('shadow toggle is not voice-settable', () {
      expect(chatSettingSpecs.containsKey('jev_shadow_enabled'), isFalse);
      expect(chatSettingSpecs.keys.any((k) => k.contains('jev')), isFalse);
    });
  });

  group('platform split gating', () {
    test('local sidecar allowed only on Windows hub', () {
      expect(jevLocalSidecarAllowed(TargetPlatform.windows), isTrue);
      expect(jevLocalSidecarAllowed(TargetPlatform.android), isFalse);
      expect(jevLocalSidecarAllowed(TargetPlatform.iOS), isFalse);
      expect(
          jevLocalSidecarAllowed(TargetPlatform.windows, isWeb: true), isFalse);
      expect(jevHostKindFor(TargetPlatform.android), JevHostKind.mobileEud);
    });

    test('no hub URL = rules-only producer, even on mobile', () {
      const inner = RuleBasedChatProducer();
      final p = buildDeciderChatProducer(
        inner: inner,
        config: const JevDeciderConfig(shadowEnabled: true),
        enabled: () => true,
        platform: TargetPlatform.android,
      );
      expect(identical(p, inner), isTrue);
    });

    test('hub URL must be loopback/LAN http, never public', () {
      Uri? ep(String u) => JevDeciderConfig(hubUrl: u).hubEndpoint;
      expect(ep('http://127.0.0.1:8791')?.path, '/v1/systemone');
      expect(ep('http://192.168.1.50:8791'), isNotNull);
      expect(ep('http://10.0.0.5:8791'), isNotNull);
      expect(ep('http://hub.local:8791'), isNotNull);
      expect(ep('http://8.8.8.8:8791'), isNull);
      expect(ep('https://example.com'), isNull);
      expect(ep('http://user:pass@127.0.0.1:8791'), isNull);
      expect(ep(''), isNull);
    });

    test('no heavy model asset is bundled in the app', () {
      final pubspec = File('pubspec.yaml').readAsStringSync().toLowerCase();
      expect(pubspec.contains('qwen3'), isFalse);
      expect(pubspec.contains('jev'), isFalse);
      expect(pubspec.contains('.gguf'), isFalse);
    });
  });

  group('protocol parsing', () {
    test('valid systemone response parses; probs renormalize', () {
      const req = DeciderRequest(state: {}, questions: [
        ChoiceQuestion('intent', 'pick', {'a': 'A', 'b': 'B'}),
        NoulQuestion('is_command', 'cmd?',
            trueCriteria: 't', falseCriteria: 'f'),
        ScoreQuestion('addressedness', 'grade', ['x', 'y', 'z']),
      ]);
      final r = parseDeciderResponse(
          '{"model":"head-v0","answers":{'
          '"intent":{"choice":"a","probabilities":{"a":8,"b":2}},'
          '"is_command":{"noul":0.9},'
          '"addressedness":{"probabilities":{"0":0,"1":1,"2":3}}}}',
          req);
      expect(r.choice('intent')!.confidence, closeTo(0.8, 1e-9));
      expect(r.choice('intent')!.margin, closeTo(0.6, 1e-9));
      expect(r.noul('is_command')!.probabilityTrue, 0.9);
      expect(r.score('addressedness')!.score, closeTo(1.75, 1e-9));
    });

    test('unoffered choice / malformed body throws (fail-open)', () {
      const req = DeciderRequest(state: {}, questions: [
        ChoiceQuestion('intent', 'pick', {'a': 'A'}),
      ]);
      expect(
          () => parseDeciderResponse(
              '{"answers":{"intent":{"choice":"run_dart",'
              '"probabilities":{"a":1}}}}',
              req),
          throwsFormatException);
      expect(
          () => parseDeciderResponse('not json', req), throwsFormatException);
    });
  });

  group('review fixes: wired gating + fail-open sink', () {
    test('shadowEnabled false = rules only even with hub + toggle on', () {
      const inner = RuleBasedChatProducer();
      final p = buildDeciderChatProducer(
        inner: inner,
        config: const JevDeciderConfig(
            shadowEnabled: false, hubUrl: 'http://127.0.0.1:8791'),
        enabled: () => true,
        platform: TargetPlatform.windows,
      );
      expect(identical(p, inner), isTrue);
    });

    test('mobile loopback hub refused; mobile LAN hub is thin client', () {
      const inner = RuleBasedChatProducer();
      final loop = buildDeciderChatProducer(
        inner: inner,
        config: const JevDeciderConfig(
            shadowEnabled: true, hubUrl: 'http://127.0.0.1:8791'),
        enabled: () => true,
        platform: TargetPlatform.android,
      );
      expect(identical(loop, inner), isTrue,
          reason: 'loopback on mobile would imply a local sidecar');
      final lan = buildDeciderChatProducer(
        inner: inner,
        config: const JevDeciderConfig(
            shadowEnabled: true, hubUrl: 'http://192.168.1.50:8791'),
        enabled: () => true,
        platform: TargetPlatform.android,
      );
      expect(lan, isA<DeciderChatProducer>());
      final web = buildDeciderChatProducer(
        inner: inner,
        config: const JevDeciderConfig(
            shadowEnabled: true, hubUrl: 'http://192.168.1.50:8791'),
        enabled: () => true,
        platform: TargetPlatform.windows,
        isWeb: true,
      );
      expect(identical(web, inner), isTrue);
      final linux = buildDeciderChatProducer(
        inner: inner,
        config: const JevDeciderConfig(
            shadowEnabled: true, hubUrl: 'http://127.0.0.1:8791'),
        enabled: () => true,
        platform: TargetPlatform.linux,
      );
      expect(identical(linux, inner), isTrue);
    });

    test('hub URL rejects bad octets and bad ports', () {
      Uri? ep(String u) => JevDeciderConfig(hubUrl: u).hubEndpoint;
      expect(ep('http://192.168.999.999:8791'), isNull);
      expect(ep('http://127.999.0.1:8791'), isNull);
      expect(ep('http://10.0.0.1:99999'), isNull);
      expect(ep('http://10.0.0.1:0'), isNull);
      expect(ep('http://[::1]:8791'), isNotNull);
    });

    test('throwing shadow sink never breaks the reply', () async {
      final fake = FakeDecider(choice: 'status');
      final producer = DeciderChatProducer(
        inner: const RuleBasedChatProducer(),
        decider: fake,
        enabled: () => true,
        onShadow: (_) => throw StateError('sink broken'),
      );
      final r = await producer.produce(
          'blorp the widget please', _ctx, _snap());
      expect(r, isA<ParsedUnknown>());
      expect(fake.calls, 1);
    });

    test('candidate naming is whole-word, not substring', () {
      // "scotch" must not offer CoT settings; "phone" must not
      // offer tile 1:1 (substring "one") — phone-tier is
      // legitimately named by the word phone.
      expect(
          jevDeciderCandidates('scotch tape please')
              .where((c) => c.action?.name == JevActions.setSetting),
          isEmpty);
      expect(jevDeciderCandidates('phone home').map((c) => c.id),
          isNot(contains('set_tile_one_to_one_on')));
      final named = jevDeciderCandidates('kill the cot emit thing')
          .map((c) => c.id)
          .toList();
      expect(named, contains('set_cot_emit_enabled_off'));
    });

    test('alerts-on candidate does not claim asks-first', () {
      final cands = jevDeciderCandidates('alerts please');
      final on = cands.singleWhere((c) => c.id == 'set_alerts_enabled_on');
      final off = cands.singleWhere((c) => c.id == 'set_alerts_enabled_off');
      expect(on.wouldNeedConfirm, isFalse);
      expect(on.description, isNot(contains('asks first')));
      expect(off.wouldNeedConfirm, isTrue);
      expect(off.description, contains('asks first'));
    });

    test('shadow log appends serialize and cap', () async {
      final dir = await Directory.systemTemp.createTemp('jev_shadow_test');
      try {
        final store =
            FileChatHarnessStore(dir, jevShadowLogMaxEntries: 5);
        // 120 concurrent appends: no interleaved/corrupt lines,
        // and the cap trims to the newest entries.
        await Future.wait([
          for (var i = 0; i < 120; i++)
            store.appendJevShadowEntry(DeciderShadowEntry(
                input: 'input $i', verdict: 'shadow_ambient')),
        ]);
        final lines = await store.jevShadowLogFile.readAsLines();
        expect(lines.length, lessThanOrEqualTo(105));
        for (final l in lines) {
          expect(l, contains('"would_execute":false'));
        }
        expect(lines.last, contains('input 119'));
        // Default OFF persistence round-trip.
        expect(await store.loadJevShadowEnabled(), isFalse);
        await store.saveJevShadowEnabled(true);
        expect(await store.loadJevShadowEnabled(), isTrue);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}
