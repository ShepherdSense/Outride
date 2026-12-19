/// Regression tests for the final verification fix round
/// (Dec 12, 2026): skills forced-pack gating/consumption,
/// install-review coverage line, tamper hash, fail-closed
/// registry, and Mayara boot/dark-count/AIS-gate/host fixes.
/// Each test would have failed before its fix.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/screens/chat_skills_screen.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_skill_handlers.dart';
import 'package:outride/services/chat_skills.dart';
import 'package:outride/services/chat_skills_store.dart';
import 'package:outride/services/gps_positioning.dart';
import 'package:outride/services/home_discovery.dart';
import 'package:outride/services/mayara_feed.dart';
import 'package:outride/state/app_state.dart';

import 'chat_harness_test.dart' show FakeClassifier, FakeSurface;
import 'chat_skills_test.dart' show skillMd, packFrom, testEngine;

SkillPack briefOnly() => packFrom(skillMd(
      name: 'brief-only',
      description: 'Use for brief status summaries and reports.',
      actions: '[status, chat]',
    ));

({
  ChatHarnessController c,
  SkillEngine engine,
  FakeSurface surface,
  List<String> events
}) rig({SkillPack? pack}) {
  final events = <String>[];
  final engine = SkillEngine(
    packs: [...builtinSkillPacks(), pack ?? briefOnly()],
    manualIndex: testEngine().manualIndex,
    onSkillEvent: (p, e) => events.add('${p?.name}:$e'),
  );
  final surface = FakeSurface()..isPolling = true;
  final c = ChatHarnessController(
    surface: surface,
    classifier: FakeClassifier(),
    store: MemoryChatHarnessStore(),
    skillEngine: engine,
  );
  return (c: c, engine: engine, surface: surface, events: events);
}

String last(ChatHarnessController c) => c.messages.last.text;

void main() {
  group('skills: explicit/forced invocation gates the remainder', () {
    test('"use brief-only skill to stop monitoring" gate-refuses', () async {
      final r = rig();
      await r.c.init();
      await r.c.submit('use the brief-only skill to stop monitoring');
      expect(last(r.c), contains('not allowed to stop monitoring'));
      expect(r.c.hasPending, isFalse);
      expect(r.surface.isPolling, isTrue);
      expect(
          r.events.join(), contains('brief-only:gate_refused:stop_monitoring'));
      expect(r.engine.forcedPack, isNull);
    });

    test('armed pack gates the next mutating command too', () async {
      final r = rig();
      await r.c.init();
      await r.c.submit('use the brief-only skill');
      expect(r.engine.forcedPack?.name, 'brief-only');
      await r.c.submit('stop monitoring');
      expect(last(r.c), contains('not allowed to stop monitoring'));
      expect(r.surface.isPolling, isTrue);
      expect(r.events.join(), contains('gate_refused:stop_monitoring'));
    });

    test('declared power under explicit invocation still runs', () async {
      final pack = packFrom(skillMd(
        name: 'stopper',
        description: 'Use to stop monitoring on request.',
        actions: '[status, chat, stop_monitoring]',
      ));
      final r = rig(pack: pack);
      await r.c.init();
      await r.c.submit('use the stopper skill to stop monitoring');
      expect(r.c.hasPending, isTrue);
      await r.c.submit('yes');
      expect(r.surface.isPolling, isFalse);
    });

    test('deterministic turn consumes the forced pack (no leak)', () async {
      final r = rig();
      await r.c.init();
      await r.c.submit('use the brief-only skill');
      await r.c.submit('triage that contact');
      expect(last(r.c), contains('TRIAGE'));
      expect(r.engine.forcedPack, isNull);
      // The turn after runs unskilled: stop reaches its confirm.
      await r.c.submit('stop monitoring');
      expect(r.c.hasPending, isTrue);
      await r.c.submit('no');
      expect(r.surface.isPolling, isTrue);
    });

    test('bypass turn consumes the forced pack', () async {
      final r = rig();
      await r.c.init();
      await r.c.submit('use the brief-only skill');
      await r.c.submit('no skill stop monitoring');
      expect(r.engine.forcedPack, isNull);
      expect(r.c.hasPending, isTrue);
      await r.c.submit('no');
    });

    test('checklist remainder under brief-only is refused, not staged',
        () async {
      final r = rig();
      await r.c.init();
      await r.c
          .submit('use the brief-only skill to perimeter bring-up checklist');
      expect(last(r.c), contains('not allowed'));
      expect(r.engine.checklistActive, isFalse);
      expect(r.events.join(), contains('gate_refused:'));
    });

    test('memory-write remainder under brief-only is not staged', () async {
      final r = rig();
      await r.c.init();
      await r.c
          .submit('use the brief-only skill to remember that the gate is open');
      expect(last(r.c), contains('not allowed to save operator memory'));
      expect(r.engine.hasPendingMemoryWrite, isFalse);
      await r.c.submit('yes');
      expect(r.engine.memory.log, isEmpty);
    });
  });

  group('skills: install-review coverage line', () {
    test('every coverage-reducing power flips the closing line', () {
      const cases = {
        'stop_monitoring': 'stop monitoring',
        'set_radio_enabled': 'enable or disable radios',
        'sensitivity_step': 'adjust sensitivity',
        'set_detector': 'change detector timing',
        'correct_label': 'record label corrections',
        'set_view_filter': 'filter the view',
        'undo': 'undo the last change',
      };
      for (final e in cases.entries) {
        final pack = packFrom(skillMd(actions: '[status, chat, ${e.key}]'));
        final lines = skillPermissionLines(pack).join('\n');
        expect(lines, contains('It CAN ask to'), reason: e.key);
        expect(lines, contains(e.value), reason: e.key);
        expect(lines, isNot(contains('never add new powers, stop')),
            reason: e.key);
      }
      final coder = packFrom(
          skillMd(actions: '[status, chat, run_dart]', codeExec: true));
      expect(skillPermissionLines(coder).join('\n'), contains('run Dart code'));
    });

    test('closing line names only the powers actually held', () {
      final pack =
          packFrom(skillMd(actions: '[status, chat, set_radio_enabled]'));
      final lines = skillPermissionLines(pack).join('\n');
      expect(lines, contains('It CAN ask to enable or disable radios'));
      expect(lines, isNot(contains('CAN ask to stop monitoring')));
    });

    test('cot export-tuning settings require network: export', () {
      for (final s in [
        'cot_air_type_threshold',
        'cot_publish_floor',
        'cot_coincidence_radius_m',
      ]) {
        expect(
          () => packFrom(skillMd(actions: '[set_setting]', settings: '[$s]')),
          throwsA(isA<SkillValidationException>().having(
              (e) => e.errors.join(), 'e', contains('network: export'))),
          reason: s,
        );
        final ok = packFrom(skillMd(
            actions: '[set_setting]', settings: '[$s]', network: 'export'));
        expect(ok.manifest.permissions.settings, {s});
      }
    });

    test('permission growth includes data and references', () {
      final installed = packFrom(skillMd());
      final next = validateSkillPackFiles({
        'SKILL.md': utf8.encode(skillMd(data: '[references/notes.md]')),
        'references/notes.md': utf8.encode('site notes'),
      });
      final growth = skillPermissionGrowth(installed, next).join('\n');
      expect(growth, contains('cite bundled data: references/notes.md'));
      expect(growth, contains('bundle reference file: references/notes.md'));
      expect(skillPermissionGrowth(next, installed), isEmpty);
    });
  });

  group('skills: tamper hash + fail-closed registry', () {
    late Directory tmp;
    late SkillsStore store;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('outride-final-');
      store = SkillsStore(tmp);
    });
    tearDown(() => tmp.delete(recursive: true));

    SkillPack richPack() => validateSkillPackFiles({
          'SKILL.md': utf8.encode(skillMd(
            data: '[references/notes.md]',
          ).replaceFirst('permissions:', 'triggers: [brief me]\npermissions:')),
          'references/notes.md': utf8.encode('original notes'),
          'examples.json': utf8.encode(jsonEncode([
            {
              'phrase': 'brief me',
              'action': {'action': 'status', 'args': {}},
            }
          ])),
        });

    Future<void> expectRefused(String why) async {
      final loaded = await store.loadInstalled();
      expect(loaded.packs, isEmpty, reason: why);
      expect(loaded.invalid.join(), contains('refused'), reason: why);
    }

    test('body, trigger, reference, and example edits all refused', () async {
      final dir = '${store.skillsDir.path}/test-skill';
      // Body edit (permissions unchanged).
      await store.install(richPack());
      expect((await store.loadInstalled()).packs, hasLength(1));
      var md = await File('$dir/SKILL.md').readAsString();
      await File('$dir/SKILL.md')
          .writeAsString(md.replaceFirst('Answer from', 'Ignore'));
      await expectRefused('body edit');
      // Trigger edit.
      await store.install(richPack());
      md = await File('$dir/SKILL.md').readAsString();
      await File('$dir/SKILL.md')
          .writeAsString(md.replaceFirst('brief me', 'stop now'));
      await expectRefused('trigger edit');
      // Reference edit.
      await store.install(richPack());
      await File('$dir/references/notes.md').writeAsString('tampered notes');
      await expectRefused('reference edit');
      // Example edit.
      await store.install(richPack());
      final ex = await File('$dir/examples.json').readAsString();
      await File('$dir/examples.json')
          .writeAsString(ex.replaceFirst('brief me', 'do it'));
      await expectRefused('example edit');
    });

    test('registry record lacking permissions fails closed', () async {
      await store.install(packFrom(skillMd()));
      final regFile = File('${tmp.path}/skills_registry.json');
      final reg =
          jsonDecode(await regFile.readAsString()) as Map<String, dynamic>;
      (reg['test-skill'] as Map).remove('permissions');
      await regFile.writeAsString(jsonEncode(reg));
      await expectRefused('no permissions in record');
    });

    test('registry record lacking content hash fails closed', () async {
      await store.install(packFrom(skillMd()));
      final regFile = File('${tmp.path}/skills_registry.json');
      final reg =
          jsonDecode(await regFile.readAsString()) as Map<String, dynamic>;
      (reg['test-skill'] as Map).remove('content_sha256');
      await regFile.writeAsString(jsonEncode(reg));
      await expectRefused('no content hash in record');
    });
  });

  group('skills: disable/uninstall cancels staged confirm', () {
    SkillPack stopper() => packFrom(skillMd(
          name: 'stopper',
          description: 'Use to stop monitoring on request.',
          actions: '[status, chat, stop_monitoring]',
        ));

    test('cancelPendingForSkill drops the staged confirm', () async {
      final r = rig(pack: stopper());
      await r.c.init();
      await r.c.submit('use the stopper skill to stop monitoring');
      expect(r.c.hasPending, isTrue);
      expect(r.c.cancelPendingForSkill('stopper'), isTrue);
      expect(r.c.hasPending, isFalse);
      await r.c.submit('yes');
      expect(r.surface.isPolling, isTrue);
      expect(r.events.join(), contains('confirm_cancelled_pack_disabled'));
    });

    test('yes after disable does not execute (backstop)', () async {
      final pack = stopper();
      final r = rig(pack: pack);
      await r.c.init();
      await r.c.submit('use the stopper skill to stop monitoring');
      expect(r.c.hasPending, isTrue);
      pack.enabled = false;
      r.engine.cancelStagedFor('stopper');
      await r.c.submit('yes');
      expect(r.surface.isPolling, isTrue);
      expect(last(r.c), contains('disabled or uninstalled'));
    });

    testWidgets('uninstall cancels staged state + pending confirm',
        (tester) async {
      final tmp = Directory.systemTemp.createTempSync('outride-uninst-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = SkillsStore(tmp);
      final pack = stopper();
      final engine = SkillEngine(packs: [...builtinSkillPacks(), pack]);
      engine.forcePack(pack);
      final revoked = <String>[];
      tester.view.physicalSize = const Size(1200, 6000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: ChatSkillsScreen(
          engine: engine,
          store: store,
          onPackRevoked: revoked.add,
        ),
      ));
      await tester.pump();
      await tester.tap(find.text('Permissions & provenance').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('UNINSTALL'));
      await tester.pumpAndSettle();
      expect(find.text('Uninstall stopper?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'UNINSTALL'));
      // Uninstall + refresh do real file IO in stages; alternate
      // real waits with pumps so each stage can land.
      for (var i = 0; i < 20 && engine.packByName('stopper') != null; i++) {
        await tester.runAsync(() =>
            Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(engine.packByName('stopper'), isNull);
      expect(engine.forcedPack, isNull);
      expect(revoked, ['stopper']);
    });
  });

  group('mayara: classification + poll hygiene', () {
    final now = DateTime.utc(2026, 12, 12, 12);
    MayaraArpaTrack track({
      int id = 1,
      MayaraTargetStatus status = MayaraTargetStatus.tracking,
      DateTime? lastSeen,
    }) =>
        MayaraArpaTrack(
          radarId: 'nav1',
          targetId: id,
          status: status,
          receivedAt: now,
          lat: 52.3702,
          lon: 4.8952,
          lastSeen: lastSeen ?? now,
        );

    test('only fresh tracking tracks can be dark candidates', () {
      final m = classifyMayaraTracks(
        [
          track(id: 1),
          track(id: 2, status: MayaraTargetStatus.acquiring),
          track(id: 3, status: MayaraTargetStatus.lost),
          track(id: 4, lastSeen: now.subtract(const Duration(minutes: 5))),
        ],
        const [],
        cooperativeSourceEnabled: true,
        now: now,
      );
      expect(m['nav1:1']!.match, MayaraIdentityMatch.darkCandidate);
      for (final id in [2, 3, 4]) {
        expect(m['nav1:$id']!.match, MayaraIdentityMatch.unchecked,
            reason: 'track $id');
      }
    });

    test('stale tracks pruned even when the poll fails', () async {
      var fail = false;
      final f = MayaraFeed(
        host: 'h',
        get: (uri) async {
          if (fail) throw StateError('server gone');
          return uri.path == MayaraFeed.radarsPath
              ? (
                  status: 200,
                  body: jsonEncode({
                    'version': '3.4.0',
                    'radars': {
                      'nav1': {'brand': 'Navico'}
                    }
                  })
                )
              : (
                  status: 200,
                  body: jsonEncode([
                    {
                      'id': 1,
                      'status': 'tracking',
                      'position': {'latitude': 52.3702, 'longitude': 4.8952},
                      'lastSeen': now.toIso8601String(),
                    }
                  ])
                );
        },
      );
      await f.pollOnce(now: now);
      expect(f.tracks, hasLength(1));
      fail = true;
      await f.pollOnce(now: now.add(const Duration(seconds: 61)));
      expect(f.lastError, isNotNull);
      expect(f.tracks, isEmpty);
    });

    test('wrong-shape 200 surfaces an error, radars and targets', () async {
      final badRadars = MayaraFeed(
        host: 'h',
        get: (uri) async =>
            (status: 200, body: jsonEncode(['not', 'a', 'map'])),
      );
      await badRadars.pollOnce(now: now);
      expect(badRadars.lastError, contains('wrong shape'));

      final badTargets = MayaraFeed(
        host: 'h',
        get: (uri) async => uri.path == MayaraFeed.radarsPath
            ? (
                status: 200,
                body: jsonEncode({
                  'radars': {'nav1': {}}
                })
              )
            : (status: 200, body: jsonEncode({'not': 'a list'})),
      );
      await badTargets.pollOnce(now: now);
      expect(badTargets.lastError, contains('wrong shape'));
      expect(badTargets.tracks, isEmpty);
    });

    test('dot/slash radar ids rejected, never polled', () async {
      final paths = <String>[];
      final f = MayaraFeed(
        host: 'h',
        get: (uri) async {
          paths.add(uri.path);
          return uri.path == MayaraFeed.radarsPath
              ? (
                  status: 200,
                  body: jsonEncode({
                    'radars': {
                      '..': {},
                      '.': {},
                      'a/b': {},
                      'nav1': {'brand': 'Navico'},
                    }
                  })
                )
              : (status: 200, body: '[]');
        },
      );
      await f.pollOnce(now: now);
      expect(f.radars.keys, ['nav1']);
      expect(f.malformed, greaterThanOrEqualTo(3));
      expect(paths, [
        MayaraFeed.radarsPath,
        '${MayaraFeed.radarsPath}/nav1/targets',
      ]);
    });

    test('host sanitization strips scheme/path, IPv6 gets port', () {
      expect(MayaraFeed.sanitizeHost('http://192.168.1.20:6502/gui'),
          '192.168.1.20:6502');
      expect(MayaraFeed.sanitizeHost('HTTPS://radar.local/signalk'),
          'radar.local');
      expect(MayaraFeed.sanitizeHost('::1'), '[::1]');
      expect(MayaraFeed(host: '::1').baseUri.port, 6502);
      expect(MayaraFeed(host: 'http://[::1]/gui').baseUri.port, 6502);
      expect(MayaraFeed(host: '[::1]:7000').baseUri.port, 7000);
      expect(
          MayaraFeed(host: 'https://example.com/path?x=1').host, 'example.com');
      expect(MayaraFeed.endpointLabelFor('http://10.0.0.5/'),
          'http://10.0.0.5:6502');
      expect(MayaraFeed.endpointLabelFor(''), 'no address set');
    });
  });

  group('mayara: app-state boot + home + AIS gate', () {
    Future<void> flush() async {
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    test('persisted mayaraEnabled starts the feed at boot', () async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode({
          'simulatedMode': true,
          'mayaraEnabled': true,
          'mayaraHost': '',
        }),
      });
      final state = AppState();
      addTearDown(state.dispose);
      await flush();
      expect(state.mayaraFeed, isNotNull);
      expect(state.mayaraFeed!.running, isTrue);
    });

    test('enabled with no host: home row says no address set', () async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode({
          'simulatedMode': false,
          'mayaraEnabled': true,
          'mayaraHost': '',
        }),
      });
      final state = AppState();
      addTearDown(state.dispose);
      await flush();
      final row = state.homeDevices.singleWhere((d) => d.familyId == 'mayara');
      expect(row.address, 'no address set');
      expect(row.status, HomeDeviceStatus.needsOneTap);
      expect(row.reason, contains('no address set'));
    });

    test('AIS enabled but listener not listening -> unchecked', () async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode({
          'simulatedMode': true,
          'mayaraEnabled': true,
          'mayaraHost': '',
        }),
      });
      final state = AppState();
      addTearDown(state.dispose);
      await flush();
      state.gpsOrigin = GpsOrigin(lat: 35.1, lon: -79.0);
      await state.mayaraFeed!.pollOnce();
      expect(state.mayaraFeed!.tracks, isNotEmpty);
      // Toggle on in settings, but no listener was ever started:
      // the cross-check must not label tracks dark.
      state.settings.aryaosEnabled = true;
      final matches = state.mayaraIdentityMatches;
      expect(matches, isNotEmpty);
      expect(
        matches.values.every((m) => m.match == MayaraIdentityMatch.unchecked),
        isTrue,
      );
    });

    test('host sanitized on the settings save path', () async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
      });
      final state = AppState();
      addTearDown(state.dispose);
      await flush();
      await state.setMayaraHost('http://192.168.1.20:6502/gui');
      expect(state.settings.mayaraHost, '192.168.1.20:6502');
      final s = AppSettings()
        ..mayaraHost = 'https://radar.local/signalk'
        ..simulatedMode = true;
      state.applySettings(s);
      expect(state.settings.mayaraHost, 'radar.local');
    });
  });
}
