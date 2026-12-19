/// Deterministic engine (Dec 14 2026): no loaded LLM; every
/// AppSettings field reachable by command; coverage fails
/// loudly on gaps. Sole exclusion: arcgisApiKey (secret).
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/state/app_state.dart';

String snake(String n) =>
    n.replaceAllMapped(RegExp(r'(?<=[a-z0-9])[A-Z]'),
        (m) => '_${m[0]!.toLowerCase()}');

void main() {
  test('coverage: every AppSettings field has a command spec', () {
    final keys = AppSettings().toJson().keys.toSet()
      ..addAll(['radioIp', 'subnet']);
    final missing = <String>[];
    // Trust-state exclusions (review Dec 14): cert pin,
    // attestations and controller-confirmation flags are
    // never voice-settable.
    const excluded = {
      'zmetaIngestFp', 'zmetaSecured',
      'zerotierIpConfirmed', 'zerotierIpStatus',
    };
    for (final k in keys) {
      if (excluded.contains(k)) continue;
      if (!chatSettingSpecs.containsKey(snake(k))) missing.add(k);
    }
    expect(missing, isEmpty,
        reason: 'settings without deterministic commands: $missing');
    expect(chatSettingSpecs.containsKey('arcgis_api_key'), isFalse,
        reason: 'secret must never be voice-settable');
  });

  test('parser: bool/int/string settings by label', () {
    const p = ChatIntentParser();
    const ctx = ChatParseContext(
        nodeIds: {}, linkKeys: {}, radioRefs: [], hasEvents: false);
    JevAction? parse(String s) {
      final r = p.parse(s, ctx);
      return r is ParsedAction ? r.action : null;
    }
    var r = parse('turn mayara enabled on');
    expect(r?.name, JevActions.setSetting);
    expect(r?.args['setting'], 'mayara_enabled');
    r = parse('set cot stale seconds to thirty');
    expect(r?.args['value'], 30);
    r = parse('set zmeta host to example.local');
    expect(r?.args['value'], 'example.local');
    r = parse('cut zmeta heartbeat enabled on');
    expect(r?.args['value'], true);
    r = parse('apagar cot listen enabled');
    expect(r?.args['value'], false);
  });

  test('confirmation: consequential setting changes ask first', () {
    final a = JevAction.tryCreate(JevActions.setSetting,
        {'setting': 'simulated_mode', 'value': true})!;
    expect(jevNeedsConfirm(a), isTrue);
  });
}
