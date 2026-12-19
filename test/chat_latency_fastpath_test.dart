import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_qwen_model.dart';
import 'package:outride/services/chat_qwen_producer.dart';

class _Engine implements ChatModelEngine {
  int calls = 0;
  @override
  Future<String> completeJson(
      {required String systemPrompt,
      required String userPrompt,
      required String jsonSchema}) async {
    calls++;
    return '{"action":"chat","args":{"reply":"hi"}}';
  }
}

class _Mgr extends QwenModelManager {
  _Mgr(this.e) : super(modelDir: Directory.systemTemp);
  final _Engine e;
  @override
  bool get isReady => true;
  @override
  QwenModelState get state => QwenModelState.ready;
  @override
  Future<String> completeJson(
          {required String systemPrompt,
          required String userPrompt,
          required String jsonSchema}) =>
      e.completeJson(
          systemPrompt: systemPrompt,
          userPrompt: userPrompt,
          jsonSchema: jsonSchema);
}

void main() {
  final ctx = ChatParseContext(
      nodeIds: const {}, linkKeys: const {}, radioRefs: const [], hasEvents: false);
  const snap = ChatModelSnapshot(
      polling: false, simulatedMode: false, driverCount: 0, linkCount: 0,
      disturbedLinks: [], dipThresholdDb: 6, wifiDipThresholdDb: 6,
      latestEvent: null, radios: [], integrations: [], nodes: [],
      links: [], settings: []);

  test('clear commands skip the model entirely', () async {
    for (final words in [
      'start monitoring',
      'turn the sensitivity down',
      "what's connected?",
      'scan for new sensors',
      'search for new devices',
    ]) {
      final e = _Engine();
      final logs = <String>[];
      final p = QwenJevProducer(manager: _Mgr(e), debugLog: logs.add);
      final r = await p.produce(words, ctx, snap);
      expect(r, isA<ParsedAction>(), reason: words);
      expect(e.calls, 0, reason: words);
      expect(logs.single, contains('"modelCalls":0'), reason: words);
      expect(logs.single, contains('"ms":'), reason: words);
    }
  });

  test('conversation still goes to the model', () async {
    final e = _Engine();
    final p = QwenJevProducer(manager: _Mgr(e));
    final r = await p.produce('what is the fetch ball for', ctx, snap);
    expect(e.calls, greaterThan(0));
    expect(r, isA<ParsedAction>());
  });

  test('questions/hypotheticals never fast-path a mutation (B1)',
      () async {
    for (final words in [
      'what happens if i start monitoring?',
      'should i turn the sensitivity down?',
      'why is the sensitivity up so high?',
      'are alerts on?',
      "don't scan for new sensors",
      'how do i scan for new sensors?',
    ]) {
      final e = _Engine();
      final p = QwenJevProducer(manager: _Mgr(e));
      await p.produce(words, ctx, snap);
      expect(e.calls, greaterThan(0), reason: words);
    }
  });
}
