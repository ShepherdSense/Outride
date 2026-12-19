/// File-backed [ChatHarnessStore]: labels as JSONL
/// (`chat_labels.jsonl`), the ignored set as JSON
/// (`chat_harness_state.json`), and the autopilot audit log as JSONL
/// (`chat_autopilot_log.jsonl`), all in the app documents directory
/// — the same persistence neighbourhood as `device_signatures.json`
/// and the bench recorder. A missing file means "nothing recorded
/// yet", never an error. Reads degrade to empty on I/O failure;
/// writes return false on I/O failure (instead of silently
/// swallowing it) so the controller can report the failure
/// honestly rather than claiming "Saved".
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'chat_decider.dart';
import 'chat_harness.dart';

class FileChatHarnessStore
    implements ChatHarnessStore, CodeExecSwitchStore, JevShadowSwitchStore {
  FileChatHarnessStore(this.dir,
      {this.autopilotLogMaxEntries = 1000,
      this.jevShadowLogMaxEntries = 5000});

  /// Production factory: resolves the app documents directory.
  static Future<FileChatHarnessStore> load() async {
    final dir = await getApplicationDocumentsDirectory();
    return FileChatHarnessStore(dir);
  }

  final Directory dir;

  /// Cap on the autopilot audit log (entries kept). Mutable so
  /// the page can wire it to the autopilot's auditLogMaxEntries —
  /// the autopilot itself consumes this cap (S8).
  int autopilotLogMaxEntries;

  /// Cap on the Jev shadow audit log (entries kept, oldest
  /// dropped). The log carries raw operator words, so it must
  /// not grow without bound on the hub.
  final int jevShadowLogMaxEntries;

  /// Serializes shadow-log appends so rapid turns cannot
  /// interleave partial JSONL lines.
  Future<void> _jevShadowAppendChain = Future<void>.value();

  File get _labelsFile => File('${dir.path}/chat_labels.jsonl');
  File get _stateFile => File('${dir.path}/chat_harness_state.json');
  File get _autopilotFile => File('${dir.path}/chat_autopilot_log.jsonl');
  File get _codeExecEnabledFile =>
      File('${dir.path}/chat_code_exec.json');
  File get _jevShadowFile => File('${dir.path}/chat_jev_shadow.json');

  /// Shadow-mode audit log (JSONL). Written only when the
  /// operator opted in; read by the calibration audit in
  /// tools/jev_trial/, never by the app itself.
  File get jevShadowLogFile =>
      File('${dir.path}/chat_jev_shadow_log.jsonl');

  @override
  Future<bool> appendLabel(ChatLabelRecord record) async {
    try {
      await _labelsFile.writeAsString(
        '${jsonEncode(record.toJson())}\n',
        mode: FileMode.append,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<ChatLabelRecord>> readLabels() async {
    try {
      if (!await _labelsFile.exists()) return [];
      final lines = await _labelsFile.readAsLines();
      final out = <ChatLabelRecord>[];
      for (final line in lines) {
        if (line.trim().isEmpty) continue;
        try {
          out.add(ChatLabelRecord.fromJson(
              jsonDecode(line) as Map<String, dynamic>));
        } catch (_) {
          // One corrupt line never kills the whole label file.
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  @override
  Future<bool> removeLastLabelFor(String eventId) async {
    try {
      if (!await _labelsFile.exists()) return false;
      final lines = await _labelsFile.readAsLines();
      var removed = false;
      final kept = <String>[];
      for (var i = lines.length - 1; i >= 0; i--) {
        final line = lines[i];
        if (!removed && line.contains(eventId)) {
          try {
            final rec = ChatLabelRecord.fromJson(
                jsonDecode(line) as Map<String, dynamic>);
            if (rec.eventId == eventId) {
              removed = true;
              continue;
            }
          } catch (_) {}
        }
        kept.add(line);
      }
      if (!removed) return false;
      await _labelsFile.writeAsString(
        kept.reversed.map((l) => '$l\n').join(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> saveIgnored(ChatIgnoredSet ignored) async {
    try {
      await _stateFile.writeAsString(jsonEncode(ignored.toJson()));
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<ChatIgnoredSet> loadIgnored() async {
    try {
      if (!await _stateFile.exists()) return const ChatIgnoredSet();
      final raw = await _stateFile.readAsString();
      return ChatIgnoredSet.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const ChatIgnoredSet();
    }
  }

  @override
  Future<void> appendAutopilotEntry(AutopilotLogEntry entry) async {
    try {
      await _autopilotFile.writeAsString(
        '${jsonEncode(entry.toJson())}\n',
        mode: FileMode.append,
      );
      final lines = await _autopilotFile.readAsLines();
      if (lines.length > autopilotLogMaxEntries + 100) {
        final kept = lines.sublist(lines.length - autopilotLogMaxEntries);
        await _autopilotFile.writeAsString(
          kept.map((l) => '$l\n').join(),
        );
      }
    } catch (_) {}
  }

  @override
  Future<List<AutopilotLogEntry>> readAutopilotLog() async {
    try {
      if (!await _autopilotFile.exists()) return [];
      final lines = await _autopilotFile.readAsLines();
      final out = <AutopilotLogEntry>[];
      for (final line in lines) {
        if (line.trim().isEmpty) continue;
        try {
          out.add(AutopilotLogEntry.fromJson(
              jsonDecode(line) as Map<String, dynamic>));
        } catch (_) {}
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  /// Code-execution kill-switch (see [CodeExecSwitchStore]): a
  /// missing or corrupt file means ON (the FULL-scope default).
  /// Writes degrade to a silent no-op on I/O failure, matching
  /// the autopilot log; the in-memory value already flipped.
  @override
  Future<bool> loadCodeExecEnabled() async {
    try {
      if (!await _codeExecEnabledFile.exists()) return true;
      final raw = await _codeExecEnabledFile.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['enabled'] is bool) {
        return decoded['enabled'] as bool;
      }
      return true;
    } catch (_) {
      return true;
    }
  }

  /// Explicit opt-in: only a persisted {"enabled": true} counts.
  /// A missing file is default-ON for operator runs but is NOT
  /// explicit consent for skill-triggered code.
  @override
  Future<bool> loadCodeExecExplicitlyOn() async {
    try {
      if (!await _codeExecEnabledFile.exists()) return false;
      final decoded = jsonDecode(await _codeExecEnabledFile.readAsString());
      return decoded is Map && decoded['enabled'] == true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> saveCodeExecEnabled(bool enabled) async {
    // Throws on failure by design: the controller saves first
    // and only flips the in-memory switch when this lands, so a
    // failed save must reach it (a swallowed failure would show
    // OFF for the session and revert to ON at restart).
    await _codeExecEnabledFile.writeAsString(
      jsonEncode({'enabled': enabled}),
    );
  }

  /// Jev shadow opt-in (see [JevShadowSwitchStore]): default OFF.
  /// A missing or corrupt file means OFF — the opposite default
  /// from code execution, because this is an experiment the
  /// operator must explicitly turn on.
  @override
  Future<bool> loadJevShadowEnabled() async {
    try {
      if (!await _jevShadowFile.exists()) return false;
      final decoded = jsonDecode(await _jevShadowFile.readAsString());
      return decoded is Map && decoded['enabled'] == true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> saveJevShadowEnabled(bool enabled) async {
    await _jevShadowFile.writeAsString(jsonEncode({'enabled': enabled}));
  }

  /// Append one shadow audit entry. Never throws: shadow
  /// logging must not break the chat. Appends are serialized
  /// and the file is trimmed to [jevShadowLogMaxEntries] lines
  /// (same pattern as the autopilot log).
  Future<void> appendJevShadowEntry(DeciderShadowEntry entry) {
    final run = _jevShadowAppendChain.then((_) async {
      try {
        await jevShadowLogFile.writeAsString(
          '${jsonEncode(entry.toJson())}\n',
          mode: FileMode.append,
        );
        final lines = await jevShadowLogFile.readAsLines();
        if (lines.length > jevShadowLogMaxEntries + 100) {
          final kept =
              lines.sublist(lines.length - jevShadowLogMaxEntries);
          await jevShadowLogFile.writeAsString(
            kept.map((l) => '$l\n').join(),
          );
        }
      } catch (_) {}
    });
    _jevShadowAppendChain = run;
    return run;
  }
}
