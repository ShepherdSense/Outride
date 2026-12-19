/// Chat autopilot tests: machine profile, hidden-settings bounds
/// and rules, audit logging, and the chat report.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_autopilot.dart';
import 'package:outride/services/chat_harness.dart';

void main() {
  group('MachineProfile', () {
    test('detect uses the real platform and never guesses a model', () {
      final profile = MachineProfile.detect(
        phoneTierActive: true,
        unavailableSources: const ['Remote ID'],
      );
      // Tests run on the Linux VM here: unidentified by design, and
      // the profile says so instead of guessing hardware.
      expect(profile.osLabel.toLowerCase(), defaultTargetPlatform.name);
      if (defaultTargetPlatform != TargetPlatform.android &&
          defaultTargetPlatform != TargetPlatform.windows) {
        expect(profile.identified, isFalse);
        expect(profile.notes.join(' '), contains('safe defaults'));
      }
      expect(profile.phoneTierActive, isTrue);
      expect(profile.unavailableSources, ['Remote ID']);
      expect(profile.micProven, isFalse);
      expect(profile.speakerProven, isFalse);
      // Receive-only is enforced on every machine.
      expect(profile.receiveOnlyEnforced, isTrue);
    });

    test('voice proof flips the flags and is logged', () {
      final autopilot = ChatAutopilot(
        profile: MachineProfile.detect(
          phoneTierActive: false,
          unavailableSources: const [],
        ),
        store: MemoryChatHarnessStore(),
      );
      autopilot.reportVoice(micProven: true);
      expect(autopilot.profile.micProven, isTrue);
      expect(autopilot.recent.length, 1);
      expect(autopilot.recent.single.setting, 'machine.micProven');
      // A repeat proof logs nothing.
      autopilot.reportVoice(micProven: true);
      expect(autopilot.recent.length, 1);
    });
  });

  group('AutopilotSettings bounds', () {
    test('every hidden setting clamps to its documented bounds', () {
      final s = AutopilotSettings();
      s.chatPollIntervalSecs = 99;
      expect(s.chatPollIntervalSecs, 5.0);
      s.chatPollIntervalSecs = 0.01;
      expect(s.chatPollIntervalSecs, 0.5);
      s.discoveryRescanSecs = 5;
      expect(s.discoveryRescanSecs, 30.0);
      s.discoveryRescanSecs = 9999;
      expect(s.discoveryRescanSecs, 600.0);
      s.voiceListenTimeoutSecs = 1;
      expect(s.voiceListenTimeoutSecs, 10.0);
      s.retryBackoffSecs = 99;
      expect(s.retryBackoffSecs, 30.0);
      s.statusBatchSize = 99;
      expect(s.statusBatchSize, 10);
      s.auditLogMaxEntries = 1;
      expect(s.auditLogMaxEntries, 100);
      s.pollSlowdownFactor = 9;
      expect(s.pollSlowdownFactor, 2.0);
      s.chatPollIntervalSecs = 1.0;
      expect(s.effectiveChatPollIntervalSecs, 1.0 * 2.0);
    });
  });

  group('evaluate rules', () {
    ChatAutopilot autopilot({bool phoneTier = false}) => ChatAutopilot(
          profile: MachineProfile(
            osLabel: 'Linux',
            identified: false,
            phoneTierActive: phoneTier,
            unavailableSources: const [],
          ),
          store: MemoryChatHarnessStore(),
        );

    test('movement freshens status; quiet slows it; no-ops log nothing', () {
      final a = autopilot();
      final changes = a.evaluate(
        polling: true,
        disturbedLinks: 2,
        driverCount: 1,
      );
      expect(a.settings.chatPollIntervalSecs, 0.5);
      expect(
        changes.map((e) => e.setting),
        contains('chatPollIntervalSecs'),
      );
      expect(changes.first.reason, contains('movement active'));

      // Same picture again: already optimal, no new entries.
      final again = a.evaluate(
        polling: true,
        disturbedLinks: 2,
        driverCount: 1,
      );
      expect(again, isEmpty);

      a.evaluate(polling: true, disturbedLinks: 0, driverCount: 1);
      expect(a.settings.chatPollIntervalSecs, 2.0);
    });

    test('phone tier slows own timers; no drivers rescan often', () {
      final a = autopilot(phoneTier: true);
      a.evaluate(polling: false, disturbedLinks: 0, driverCount: 0);
      expect(a.settings.pollSlowdownFactor, 1.5);
      // No drivers wins over the phone-tier rescan: 60 s.
      expect(a.settings.discoveryRescanSecs, 60.0);
      expect(
        a.recent.map((e) => e.reason).join(' '),
        contains('no integrations live'),
      );
      // S15: the rescan target is computed once — exactly one
      // discoveryRescanSecs entry, not a 300 followed by a 60.
      expect(
        a.recent.where((e) => e.setting == 'discoveryRescanSecs').length,
        1,
      );
      expect(
        a.recent
            .where((e) => e.setting == 'discoveryRescanSecs')
            .single
            .newValue,
        '60.0',
      );
    });

    test('hardware tier with drivers live uses full rate', () {
      final a = autopilot();
      a.evaluate(polling: true, disturbedLinks: 0, driverCount: 2);
      expect(a.settings.pollSlowdownFactor, 1.0);
      expect(a.settings.discoveryRescanSecs, 120.0);
    });

    test('the autopilot never touches user settings: no AppState here', () {
      // By construction: evaluate takes only counts. The namespace
      // has no reference to AppSettings at all — this test pins the
      // shape by asserting the settings object is only its own fields.
      final a = autopilot();
      final json = a.settings.toJson();
      expect(
        json.keys,
        unorderedEquals([
          'chatPollIntervalSecs',
          'discoveryRescanSecs',
          'voiceListenTimeoutSecs',
          'retryBackoffSecs',
          'statusBatchSize',
          'auditLogMaxEntries',
          'pollSlowdownFactor',
        ]),
      );
      expect(json.keys, isNot(contains('dipThreshold')));
      expect(json.keys, isNot(contains('alertsEnabled')));
    });
    test('evaluate tunes the other AI-managed settings too (S8)', () {
      final a = autopilot(phoneTier: true);
      a.evaluate(polling: true, disturbedLinks: 2, driverCount: 1);
      // Movement: bigger status batch; phone tier: longer retry
      // backoff and a smaller audit log.
      expect(a.settings.statusBatchSize, 10);
      expect(a.settings.retryBackoffSecs, 10.0);
      expect(a.settings.auditLogMaxEntries, 500);
      expect(a.settings.discoveryRescanSecs, 300.0);

      final b = autopilot();
      b.evaluate(polling: true, disturbedLinks: 0, driverCount: 1);
      expect(b.settings.statusBatchSize, 5);
      expect(b.settings.retryBackoffSecs, 5.0);
      expect(b.settings.auditLogMaxEntries, 1000);
      expect(b.settings.discoveryRescanSecs, 120.0);
    });
  });

  group('recentReport', () {
    test('empty autopilot says plainly that nothing was tuned', () {
      final a = ChatAutopilot(
        profile: MachineProfile.detect(
          phoneTierActive: false,
          unavailableSources: const [],
        ),
      );
      expect(a.recentReport(), contains('hasn’t tuned anything yet'));
      expect(a.recentReport(), contains('never touches detection'));
    });

    test('after tuning, the report names the change and the reason', () {
      final a = ChatAutopilot(
        profile: MachineProfile(
          osLabel: 'Android',
          identified: true,
          phoneTierActive: false,
          unavailableSources: const [],
        ),
        store: MemoryChatHarnessStore(),
      );
      a.evaluate(polling: true, disturbedLinks: 3, driverCount: 1);
      final report = a.recentReport();
      expect(report, contains('chatPollIntervalSecs'));
      expect(report, contains('movement active'));
      expect(report, contains('Machine: Android'));
    });

    test('with more than five entries the report shows the LAST five (B3)',
        () {
      final a = ChatAutopilot(
        profile: MachineProfile(
          osLabel: 'Android',
          identified: true,
          phoneTierActive: false,
          unavailableSources: const [],
        ),
        store: MemoryChatHarnessStore(),
      );
      for (var i = 0; i < 7; i++) {
        a.recent.add(AutopilotLogEntry(
          timestamp: DateTime.utc(2026, 12, 9, 16, i),
          setting: 'setting_$i',
          oldValue: 'old',
          newValue: 'new',
          reason: 'reason $i',
        ));
      }
      final report = a.recentReport();
      expect(report, contains('setting_2'));
      expect(report, contains('setting_6'));
      expect(report, isNot(contains('setting_0')));
      expect(report, isNot(contains('setting_1')));
    });
  });
}
