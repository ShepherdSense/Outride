import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/crash_log.dart';

void main() {
  test('crash log appends and heartbeat writes', () async {
    final tmp = await Directory.systemTemp.createTemp('crashlog-test');
    addTearDown(() async {
      CrashLog.instance.stop();
      await tmp.delete(recursive: true);
    });
    final c = CrashLog.instance..dirOverride = tmp;
    c.log('TEST_MARKER');
    expect(c.logFile.readAsStringSync(), contains('TEST_MARKER'));
    c.install();
    expect(c.heartbeatFile.existsSync(), isTrue);
    expect(c.cleanExitFile.existsSync(), isFalse);
  });
}
