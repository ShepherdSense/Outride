/// Operator training pack tests (Dec 11 2026): the trained
/// prompt carries the mission, subsystems, honest limits, and
/// few-shot examples; the `explain` action validates, parses
/// from operator words, and is in the model schema.
library;
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_qwen_model.dart';
import 'package:outride/services/chat_training_pack.dart';

void main() {
  group('training pack prompt', () {
    test('is the wired system prompt', () {
      expect(qwenSystemPrompt, outrideTrainingPrompt);
    });

    test('carries mission, authority, and honest limits', () {
      for (final needle in [
        'Protect the herd',
        'tripwire is the detection authority',
        'nothing vetoes the tripwire',
        'Two nodes cannot triangulate',
        'GPS receivers cannot see drones',
        'fiber-optic',
        'never a person',
        'LIKELY NOISE',
        'UNKNOWN',
        'Meshtastic',
        'NOT tripwire-grade',
        'Never invent',
        'DEFENSIVE ONLY',
        'emit the help action',
      ]) {
        expect(outrideTrainingPrompt, contains(needle), reason: needle);
      }
    });

    test('few-shot examples cover the operator tasks', () {
      for (final needle in [
        '"start sensing"',
        '"what just tripped"',
        '"how confident are you in that alert"',
        '"what does likely noise mean"',
        '"what did the camera see"',
        '"can two nodes track it"',
        '"no devices are showing up"',
        '"jam that drone"',
        '"explain"',
      ]) {
        expect(outrideTrainingPrompt, contains(needle), reason: needle);
      }
    });

    test('fits the 4096-token context with headroom', () {
      // ~4 chars/token worst case: prompt ~2.2k tokens, history
      // is capped at 8 lines x 240 chars (~0.5k), snapshot a few
      // hundred, reply capped at 256 — total fits 4096.
      expect(outrideTrainingPrompt.length, lessThan(9000));
    });
  });

  group('explain action', () {
    test('validates topics, rejects junk', () {
      expect(
        JevAction.tryCreate('explain', {'topic': 'alert'}),
        isNotNull,
      );
      expect(JevAction.tryCreate('explain', {}), isNotNull);
      expect(
        JevAction.tryCreate('explain', {'topic': 'weather'}),
        isNull,
      );
      expect(
        JevAction.tryCreate('explain', {'topic': 'alert', 'x': 1}),
        isNull,
      );
    });

    test('is in the model JSON schema', () {
      expect(qwenJevJsonSchema, contains('"explain"'));
    });

    test('parser maps operator questions to topics', () {
      const parser = ChatIntentParser();
      const ctx = ChatParseContext(
        nodeIds: {},
        linkKeys: {},
        radioRefs: [],
        hasEvents: true,
      );
      String? topicOf(String input) {
        final parsed = parser.parse(input, ctx);
        if (parsed is ParsedAction && parsed.action.name == 'explain') {
          return parsed.action.args['topic'] as String?;
        }
        return null;
      }

      expect(topicOf('explain that alert'), 'alert');
      expect(topicOf('what just tripped'), 'alert');
      expect(topicOf('what does likely noise mean'), 'noise');
      expect(topicOf('why is that track only corroborated'),
          'cooperative');
      expect(topicOf('what did the camera see'), 'vision');
      expect(topicOf('can two nodes track it'), 'limits');
      expect(topicOf('no devices are showing up'), 'troubleshoot');
    });

    test('explain never steals commands or corrections', () {
      const parser = ChatIntentParser();
      const ctx = ChatParseContext(
        nodeIds: {},
        linkKeys: {},
        radioRefs: [],
        hasEvents: true,
      );
      String? actionOf(String input) {
        final parsed = parser.parse(input, ctx);
        return parsed is ParsedAction ? parsed.action.name : null;
      }

      expect(actionOf('remote id off'), isNot('explain'));
      expect(actionOf('please turn off remote id'), 'set_setting');
      expect(actionOf('that track was a bird'), 'correct_label');
      expect(actionOf('begin monitoring'), 'start_monitoring');
      expect(actionOf('less sensitive'), 'sensitivity_step');
      expect(actionOf('please mute inbound alerts'), isNot('explain'));
      expect(actionOf('undo that track change'), isNot('explain'));
      expect(actionOf('status of remote id'), isNot('explain'));
    });

    test('offensive request is refused before explain mapping', () {
      const parser = ChatIntentParser();
      const ctx = ChatParseContext(
        nodeIds: {},
        linkKeys: {},
        radioRefs: [],
        hasEvents: true,
      );
      expect(parser.parse('jam that drone', ctx), isA<ParsedRefusal>());
    });
  });
}
