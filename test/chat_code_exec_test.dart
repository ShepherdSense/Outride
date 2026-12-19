/// Chat code execution tests: the dart_eval interpreter behind
/// `run_dart` — happy path through the bridged surface + undo,
/// malformed and throwing snippets failing gracefully with a log
/// entry and state untouched, schema length rejection, bridge
/// validation, and the log contents.
///
/// The fake surface is the same one the harness tests drive the
/// controller with — no AppState here. The executor under test is
/// the real [DartEvalChatCodeExecutor]: these tests compile and
/// run real snippets (fast — milliseconds each).
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_code_exec.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_harness_store.dart';

import 'chat_harness_test.dart' show FakeClassifier, FakeSurface;

/// Producer that answers every turn with the same `run_dart`
/// action, so the controller path (dispatch → confirm → execute
/// → undo) is exercised exactly as the page drives it.
class _RunDartProducer implements ChatIntentProducer {
  _RunDartProducer(this.code);

  final String code;

  @override
  String get description => 'test run_dart producer';

  @override
  Future<ParsedChatInput> produce(
    String raw,
    ChatParseContext ctx,
    ChatModelSnapshot snapshot, {
    List<ChatMessage> history = const [],
    String? skillPrompt,
  }) async {
    // Confirmations are deterministic, exactly like the real
    // producers — "yes" must execute the pending run, never
    // re-dispatch it as a fresh request.
    final confirmation =
        ChatIntentParser.tryConfirmation(ChatIntentParser.normalize(raw));
    if (confirmation != null) return confirmation;
    final action = JevAction.tryCreate(JevActions.runDart, {'code': code});
    if (action == null) return const ParsedUnknown('bad test action');
    return ParsedAction(action);
  }
}

/// Store whose switch SAVE always fails, so the fail-loud
/// behavior can be proven: the in-memory flip must not happen.
class _FailingSwitchStore extends MemoryChatHarnessStore {
  @override
  Future<void> saveCodeExecEnabled(bool enabled) async {
    throw StateError('disk full (test)');
  }
}

void main() {
  late FakeSurface surface;
  late List<Map<String, Object?>> logEntries;
  late DartEvalChatCodeExecutor executor;

  setUp(() {
    surface = FakeSurface();
    logEntries = [];
    executor = DartEvalChatCodeExecutor(
      logSink: (entry) async {
        logEntries.add(entry);
      },
    );
  });

  ChatHarnessController controllerFor(String code) =>
      ChatHarnessController(
        surface: surface,
        classifier: FakeClassifier(),
        store: MemoryChatHarnessStore(),
        producer: _RunDartProducer(code),
        codeExecutor: executor,
      );

  test('happy path: snippet sets a setting via the bridge, undo restores it',
      () async {
    final controller = controllerFor(
      "await setSetting('alerts_enabled', false);",
    );
    await controller.init();
    expect(surface.alerts, isTrue);

    await controller.submit('run the code');
    // run_dart always asks first.
    expect(controller.hasPending, isTrue);
    await controller.submit('yes');

    expect(surface.alerts, isFalse);
    expect(controller.canUndo, isTrue);
    expect(
      controller.messages.last.text,
      contains('Code ran'),
    );

    await controller.undo();
    expect(surface.alerts, isTrue);
    expect(controller.messages.last.text, contains('Undone'));
  });

  test('happy path: threshold setter + expression return value', () async {
    final result = await executor.run(
      "await setDipThreshold(9.0);\nreturn dipThreshold();",
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue);
    expect(surface.dip, 9.0);
    expect(result.changed, isTrue);
    expect(result.value, '9.0');
    expect(logEntries, hasLength(1));
    expect(logEntries.single['outcome'], 'success');
    expect(logEntries.single['changed'], isTrue);
  });

  test('malformed snippet fails gracefully with a log entry, state untouched',
      () async {
    final before = surface.dip;
    final result = await executor.run(
      "await setSetting('alerts_enabled', false;\n",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, isNotNull);
    expect(surface.alerts, isTrue);
    expect(surface.dip, before);
    expect(result.changed, isFalse);
    expect(logEntries, hasLength(1));
    expect(logEntries.single['outcome'], 'failure');
    expect(logEntries.single['error'], isNotNull);
    expect(
      (logEntries.single['code'] as String),
      contains('setSetting'),
    );
  });

  test('throwing snippet leaves state unchanged (snapshot rollback)',
      () async {
    final result = await executor.run(
      "await setSetting('alerts_enabled', false);\n"
      "await setDipThreshold(9.0);\n"
      "throw StateError('boom');",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('boom'));
    // Both writes rolled back.
    expect(surface.alerts, isTrue);
    expect(surface.dip, 6.0);
    expect(logEntries.single['outcome'], 'failure');
  });

  test('dart:io file read never reaches the interpreter (B2)', () async {
    // A snippet that defines its own main CAN carry `import
    // 'dart:io'` past the wrapper — so the executor rejects the
    // import up front, before compiling. NOTE the rejection is
    // the layer that matters: dart_eval's default-deny
    // permissions refuse File/network/process access, but
    // `Platform.environment` / `Platform.executable` carry NO
    // permission check — a plain `import 'dart:io'` read 63
    // environment keys live before the real import scan landed
    // (probe Dec 9). The scan is what keeps that read out.
    final before = surface.dip;
    final result = await executor.run(
      "import 'dart:io';\n"
      "dynamic main() { return File('/etc/hostname').readAsStringSync(); }",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(result.error, contains('dart:io'));
    expect(surface.dip, before);
    expect(result.changed, isFalse);
    expect(logEntries.single['outcome'], 'failure');
  });

  test('documented bridge pattern compiles: import + await (B3)', () async {
    // The exact pattern chatBridgeApiDoc tells the model to write.
    // Before the import-hoisting fix this failed to compile: the
    // import landed inside the generated main() body.
    final result = await executor.run(
      "import 'package:outride/chat_bridge.dart';\n"
      'await setDipThreshold(9.0);',
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(surface.dip, 9.0);
    expect(result.changed, isTrue);
  });

  test('an allowed dart: import is hoisted and runs', () async {
    final result = await executor.run(
      "import 'dart:math';\nreturn sqrt(16);",
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(result.value, '4.0');
  });

  test('dart:io import is rejected up front (B2)', () async {
    // Own-main form: the import reaches the top level, so the
    // rejection must run on the snippet's imports, not on the
    // wrapper shape.
    final result = await executor.run(
      "import 'dart:io';\n"
      'dynamic main() { return Platform.environment.length; }',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(result.error, contains('dart:io'));
    expect(logEntries.single['outcome'], 'failure');
  });

  test('dart:io import is rejected in statement form too (B2)', () async {
    final result = await executor.run(
      "import 'dart:io';\nawait setDipThreshold(9.0);",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(surface.dip, 6.0);
  });

  test('dart:isolate import is rejected (B2 defence in depth)', () async {
    final result = await executor.run(
      "import 'dart:isolate';\nreturn 1;",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(result.error, contains('dart:isolate'));
  });

  test('dart:io as a second directive on the same line is rejected '
      '(B1 scan)', () async {
    // The old line-anchored regex only read the FIRST import on
    // the line and hoisted the whole line — the second directive
    // compiled. The real scan reads every directive.
    final result = await executor.run(
      "import 'dart:core'; import 'dart:io';\n"
      'dynamic main() { return Platform.environment.length; }',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(result.error, contains('dart:io'));
    expect(logEntries.single['outcome'], 'failure');
  });

  test('dart:io with a comment between keyword and URI is rejected '
      '(B1 scan)', () async {
    final result = await executor.run(
      "import /* c */ 'dart:io';\n"
      'dynamic main() { return Platform.environment.length; }',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(result.error, contains('dart:io'));
  });

  test('dart:io after a leading block comment is rejected (B1 scan)',
      () async {
    final result = await executor.run(
      "/* x */ import 'dart:io';\n"
      'dynamic main() { return Platform.environment.length; }',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(result.error, contains('dart:io'));
  });

  test('dart:io export is rejected (B1 scan)', () async {
    final result = await executor.run(
      "export 'dart:io';\n"
      'dynamic main() { return 1; }',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import not allowed'));
    expect(result.error, contains('dart:io'));
  });

  test('an import mentioned inside a string is not rejected '
      '(B1 scan, no false hit)', () async {
    final result = await executor.run(
      "dynamic main() { var s = '''import 'dart:io';'''; return s.length; }",
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(result.value, '17');
  });

  test('an import mentioned inside interpolation is not rejected '
      '(B1 scan, no false hit)', () async {
    // Inner string is `import 'dart:io'` (16 chars, no trailing
    // semicolon) — the scan must skip the whole interpolation
    // without treating the quoted import as a directive.
    final result = await executor.run(
      "dynamic main() { var x = '\${'import \\'dart:io\\''}'; return x.length; }",
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(result.value, '16');
  });

  test('an import mentioned inside a raw string is not rejected '
      '(B1 scan, no false hit)', () async {
    final result = await executor.run(
      'dynamic main() { var s = r"import \'dart:io\';"; return s.length; }',
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(result.value, '17');
  });

  test('an unterminated string fails closed (B1 scan)', () async {
    final result = await executor.run(
      "dynamic main() { var s = 'abc; return 1; }",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import scan failed'));
  });

  test('a Timer callback cannot mutate state after the run ends (B1)',
      () async {
    final result = await executor.run(
      "import 'dart:async';\n"
      'Future<void> main() async {\n'
      '  Timer(const Duration(milliseconds: 100), () async {\n'
      '    try { await setDipThreshold(11.0); } catch (_) {}\n'
      '  });\n'
      '}',
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(surface.dip, 6.0);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(surface.dip, 6.0,
        reason: 'late Timer write must not land after the run');
  });

  test('non-integral int argument is rejected, not truncated', () async {
    // A 3.9 double never reaches the bridge: the declared int
    // parameter rejects it at compile time. The plugin's _asInt
    // guard is the second layer, for values arriving boxed as num
    // through a dynamic path. Either way the run fails and nothing
    // changes — 3.9 never silently becomes 3.
    final result = await executor.run(
      'await setConfirmPolls(3.9);',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(surface.confirmPolls, 2);
    expect(result.changed, isFalse);
  });

  test('throwing snippet via the controller changes nothing and is not undoable',
      () async {
    final controller = controllerFor(
      "await setSetting('alerts_enabled', false);\nthrow 'nope';",
    );
    await controller.init();
    await controller.submit('run the code');
    await controller.submit('yes');
    expect(surface.alerts, isTrue);
    expect(controller.canUndo, isFalse);
    expect(controller.messages.last.text, contains('didn’t run'));
  });

  test('over-long snippet rejected by schema', () {
    final action = JevAction.tryCreate(
      JevActions.runDart,
      {'code': 'x' * 8001},
    );
    expect(action, isNull);
    final ok = JevAction.tryCreate(
      JevActions.runDart,
      {'code': 'x' * 8000},
    );
    expect(ok, isNotNull);
  });

  test('over-long snippet rejected by the executor too', () async {
    final result = await executor.run('x' * 8001, ChatCodeBridge(surface));
    expect(result.success, isFalse);
    expect(result.error, contains('8000'));
    expect(logEntries.single['outcome'], 'rejected');
  });

  test('bridge rejects an unknown setting key', () async {
    final result = await executor.run(
      "await setSetting('not_a_setting', true);",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('unknown setting'));
    expect(logEntries.single['outcome'], 'failure');
  });

  test('bridge rejects an out-of-range threshold', () async {
    final result = await executor.run(
      'await setDipThreshold(99.0);',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('out of range'));
    expect(surface.dip, 6.0);
  });

  test('bridge rejects an out-of-range radio index', () async {
    final result = await executor.run(
      'await setRadioEnabled(99, false);',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('no radio 99'));
  });

  test('log entries carry snippet, timestamp, outcome, error', () async {
    await executor.run(
      "await setSetting('alerts_enabled', false);",
      ChatCodeBridge(surface),
    );
    await executor.run('this is not dart !!!', ChatCodeBridge(surface));
    expect(logEntries, hasLength(2));
    final ok = logEntries[0];
    expect(ok['outcome'], 'success');
    expect(ok['code'], contains('alerts_enabled'));
    expect(ok['timestamp'], isNotNull);
    expect(
      DateTime.tryParse(ok['timestamp'] as String),
      isNotNull,
    );
    final bad = logEntries[1];
    expect(bad['outcome'], 'failure');
    expect(bad['error'], isNotNull);
    expect(bad['code'], 'this is not dart !!!');
  });

  test('unavailable executor answers honestly and runs nothing', () async {
    final stub = UnavailableChatCodeExecutor();
    expect(stub.available, isFalse);
    final result = await stub.run(
      "await setSetting('alerts_enabled', false);",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(surface.alerts, isTrue);
    expect(result.reply, contains("isn't available"));
  });

  test('controller defaults to the real executor', () {
    final controller = ChatHarnessController(
      surface: surface,
      classifier: FakeClassifier(),
      store: MemoryChatHarnessStore(),
    );
    expect(controller.codeExecutor.available, isTrue);
  });

  test('tight synchronous loop is killed by the timeout, state untouched',
      () async {
    // The old plain-await executor could not bound this at all:
    // a `while (true) {}` blocked the UI thread until the run
    // was killed with it. The worker isolate is killed instead.
    final slow = DartEvalChatCodeExecutor(
      logSink: (entry) async {
        logEntries.add(entry);
      },
      timeout: const Duration(milliseconds: 500),
    );
    final result = await slow.run(
      'while (true) {}',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.timedOut, isTrue);
    expect(result.error, contains('Timed out'));
    expect(result.changed, isFalse);
    expect(surface.dip, 6.0);
    expect(surface.alerts, isTrue);
    expect(logEntries.single['outcome'], 'failure');
    expect(logEntries.single['error'], contains('Timed out'));
  });

  test('off-switch OFF refuses run_dart via the controller, nothing changes',
      () async {
    final store = MemoryChatHarnessStore();
    final controller = ChatHarnessController(
      surface: surface,
      classifier: FakeClassifier(),
      store: store,
      producer: _RunDartProducer(
        "await setSetting('alerts_enabled', false);",
      ),
      codeExecutor: executor,
    );
    await controller.init();
    await controller.setCodeExecEnabled(false);
    expect(controller.codeExecEnabled, isFalse);

    await controller.submit('run the code');
    // run_dart still asks confirm first (jevNeedsConfirm
    // untouched) — the gate is what the confirm approves against.
    expect(controller.hasPending, isTrue);
    await controller.submit('yes');

    expect(surface.alerts, isTrue);
    expect(controller.canUndo, isFalse);
    expect(controller.messages.last.text, contains('turned off'));
    expect(logEntries, hasLength(1));
    expect(logEntries.single['outcome'], 'rejected');
    expect(
      logEntries.single['error'],
      contains('turned off by the operator switch'),
    );
  });

  test('off-switch persists and a new controller loads it', () async {
    final store = MemoryChatHarnessStore();
    final first = ChatHarnessController(
      surface: surface,
      classifier: FakeClassifier(),
      store: store,
      producer: _RunDartProducer('return 1;'),
      codeExecutor: executor,
    );
    await first.init();
    expect(first.codeExecEnabled, isTrue);
    // Welcome carries no volatile state claims (Dec 11, 2026):
    // code-exec state lives in the switch/header, not the bubble.
    expect(first.messages.first.text, contains('Hey Jeremy'));

    await first.setCodeExecEnabled(false);
    expect(await store.loadCodeExecEnabled(), isFalse);

    final second = ChatHarnessController(
      surface: surface,
      classifier: FakeClassifier(),
      store: store,
      producer: _RunDartProducer('return 1;'),
      codeExecutor: executor,
    );
    await second.init();
    expect(second.codeExecEnabled, isFalse);
    expect(second.messages.first.text, contains('Hey Jeremy'));

    await second.setCodeExecEnabled(true);
    expect(await store.loadCodeExecEnabled(), isTrue);
  });

  test('off-switch save failure keeps the old value (fail loud)',
      () async {
    final store = _FailingSwitchStore();
    final controller = ChatHarnessController(
      surface: surface,
      classifier: FakeClassifier(),
      store: store,
    );
    await controller.init();
    expect(controller.codeExecEnabled, isTrue);
    await controller.setCodeExecEnabled(false);
    // The save failed, so the switch stays ON — the session
    // must never show OFF while the persisted value is ON.
    expect(controller.codeExecEnabled, isTrue);
    expect(await store.loadCodeExecEnabled(), isTrue);
  });

  test('off-switch is screen-only: no Jev action can flip it', () {
    // Not in the setting allowlist, so set_setting cannot name
    // it — the Jev schema rejects it before anything runs.
    expect(chatSettingSpecs.containsKey('codeExecEnabled'), isFalse);
    expect(
      JevAction.tryCreate(
        JevActions.setSetting,
        {'setting': 'codeExecEnabled', 'value': false},
      ),
      isNull,
    );
  });

  test('off-switch cannot be flipped by code', () async {
    final controller = controllerFor(
      "await setSetting('codeExecEnabled', false);",
    );
    await controller.init();
    expect(controller.codeExecEnabled, isTrue);
    await controller.submit('run the code');
    await controller.submit('yes');
    // The snippet failed (unknown setting) and the switch is
    // exactly where the operator left it.
    expect(controller.codeExecEnabled, isTrue);
    expect(surface.alerts, isTrue);
    expect(controller.messages.last.text, contains('didn’t run'));

    // Calling the setter directly is not a bridge function at
    // all — it does not compile, so it cannot run either.
    final direct = await executor.run(
      'setCodeExecEnabled(false);',
      ChatCodeBridge(surface),
    );
    expect(direct.success, isFalse);
    expect(controller.codeExecEnabled, isTrue);
  });

  test('a batch of more than 20 changes is rejected as a whole',
      () async {
    final code = List.filled(
      21,
      "await setSetting('alerts_enabled', false);",
    ).join('\n');
    final result = await executor.run(code, ChatCodeBridge(surface));
    expect(result.success, isFalse);
    expect(result.error, contains('Too many changes (21)'));
    expect(result.error, contains('at most 20'));
    expect(result.changed, isFalse);
    expect(surface.alerts, isTrue);
    expect(logEntries.single['outcome'], 'rejected');
  });

  test('a batch of exactly 20 changes still runs', () async {
    final code = List.filled(
      20,
      "await setSetting('alerts_enabled', false);",
    ).join('\n');
    final result = await executor.run(code, ChatCodeBridge(surface));
    expect(result.success, isTrue, reason: result.error);
    expect(surface.alerts, isFalse);
    expect(result.changed, isTrue);
  });

  test('worker spawn failure fails the run closed, never inline',
      () async {
    var spawnCalls = 0;
    final noIsolates = DartEvalChatCodeExecutor(
      logSink: (entry) async {
        logEntries.add(entry);
      },
      spawnWorker: (message, errorPort) async {
        spawnCalls++;
        throw StateError('no isolates here');
      },
    );
    final result = await noIsolates.run(
      "await setSetting('alerts_enabled', false);",
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('could not start'));
    expect(result.error, contains('Nothing ran'));
    expect(spawnCalls, 2, reason: 'spawn is retried once, then fails');
    expect(surface.alerts, isTrue);
    expect(logEntries.single['outcome'], 'failure');
  });

  test('one transient spawn failure is retried and still runs', () async {
    var spawnCalls = 0;
    final flaky = DartEvalChatCodeExecutor(
      logSink: (entry) async {
        logEntries.add(entry);
      },
      spawnWorker: (message, errorPort) async {
        spawnCalls++;
        if (spawnCalls == 1) throw StateError('transient');
        return defaultChatCodeWorkerSpawn(message, errorPort);
      },
    );
    final result = await flaky.run(
      "return 'recovered';",
      ChatCodeBridge(surface),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(result.value, 'recovered');
    expect(spawnCalls, 2);
  });

  test('an unterminated block comment fails the scan closed', () async {
    final result = await executor.run(
      '/* never closed\ndynamic main() { return 1; }',
      ChatCodeBridge(surface),
    );
    expect(result.success, isFalse);
    expect(result.error, contains('import scan failed'));
    expect(result.changed, isFalse);
    expect(logEntries.single['outcome'], 'failure');
  });

  test('file store persists the switch; missing or corrupt means ON',
      () async {
    final dir = await Directory.systemTemp.createTemp('code_exec_switch_');
    try {
      final store = FileChatHarnessStore(dir);
      expect(await store.loadCodeExecEnabled(), isTrue);
      await store.saveCodeExecEnabled(false);
      expect(await store.loadCodeExecEnabled(), isFalse);
      await File('${dir.path}/chat_code_exec.json')
          .writeAsString('not json');
      expect(await store.loadCodeExecEnabled(), isTrue);
      await store.saveCodeExecEnabled(true);
      expect(await store.loadCodeExecEnabled(), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
