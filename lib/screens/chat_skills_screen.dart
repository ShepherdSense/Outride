/// Skills screen — install review, enable/disable, provenance,
/// uninstall, export, and operator-memory editing (Dec 11, 2026).
///
/// Install review is the trust moment: plain-English permissions
/// (including what the pack CANNOT do), author, version, source,
/// SHA-256, and an unsigned badge for anything not first-party.
/// Code execution is shown in red. An update that grows
/// permissions shows the diff and needs a fresh approval tap —
/// nothing installs silently, including packs dropped in the
/// watched skills/ folder.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/chat_skill_handlers.dart';
import '../services/chat_skills.dart';
import '../services/chat_skills_store.dart';
import '../theme.dart';

/// Bundled example packs (assets/example-skills/).
const exampleSkillAssets = <String, List<String>>{
  'perimeter-brief': ['SKILL.md'],
  'quiet-hours-alerts': ['SKILL.md', 'examples.json'],
  'field-notes': ['SKILL.md', 'references/site-notes.md'],
};

class ChatSkillsScreen extends StatefulWidget {
  const ChatSkillsScreen({
    super.key,
    required this.engine,
    required this.store,
    this.onPackRevoked,
  });

  final SkillEngine engine;
  final SkillsStore store;

  /// Called with a pack name when it is disabled or
  /// uninstalled, so the chat controller can cancel any
  /// pending confirm that pack staged.
  final void Function(String packName)? onPackRevoked;

  @override
  State<ChatSkillsScreen> createState() => _ChatSkillsScreenState();
}

class _ChatSkillsScreenState extends State<ChatSkillsScreen> {
  List<PendingSkillImport> _pending = [];
  final TextEditingController _pathController = TextEditingController();
  final TextEditingController _noteController = TextEditingController();
  String? _status;

  SkillEngine get _engine => widget.engine;
  SkillsStore get _store => widget.store;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshPending());
  }

  @override
  void dispose() {
    _pathController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _refreshPending() async {
    await _store.loadInstalled(); // refreshes lastInvalid
    final installed =
        _engine.packs.where((p) => !p.firstParty).map((p) => p.name).toSet();
    final pending = await _store.pendingImports(installed);
    if (mounted) setState(() => _pending = pending);
  }

  void _say(String text) {
    if (mounted) setState(() => _status = text);
  }

  // ------------------------------------------------------------
  // Install review.
  // ------------------------------------------------------------

  Future<void> _reviewPack(SkillPack pack) async {
    final existing = _engine.packByName(pack.name);
    final growth = (existing != null && !existing.firstParty)
        ? skillPermissionGrowth(existing, pack)
        : const <String>[];
    if (!mounted) return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: OutrideColors.surface,
        title: Text(
          'Install ${pack.name} v${pack.version}?',
          style: const TextStyle(color: OutrideColors.onDark),
        ),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'By ${pack.author} · ${pack.manifest.license}'
                '${pack.firstParty ? ' · Outride built-in' : ' · NOT SIGNED BY OUTRIDE'}',
                style: TextStyle(
                  color: pack.firstParty
                      ? OutrideColors.muted
                      : OutrideColors.amber,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                pack.manifest.description,
                style: const TextStyle(
                    color: OutrideColors.onDark, fontSize: 13),
              ),
              const SizedBox(height: 10),
              Text('PERMISSIONS',
                  style: OutrideType.section(11)
                      .copyWith(color: OutrideColors.accent)),
              for (final line in skillPermissionLines(pack))
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '• $line',
                    style: TextStyle(
                      color: line.startsWith('CODE EXECUTION')
                          ? OutrideColors.red
                          : OutrideColors.onDark,
                      fontSize: 13,
                      fontWeight: line.startsWith('CODE EXECUTION')
                          ? FontWeight.bold
                          : FontWeight.normal,
                    ),
                  ),
                ),
              if (growth.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text('THIS UPDATE ALSO WANTS TO:',
                    style: OutrideType.section(11)
                        .copyWith(color: OutrideColors.red)),
                for (final g in growth)
                  Text('• $g',
                      style: const TextStyle(
                          color: OutrideColors.red, fontSize: 13)),
              ],
              if (pack.manifest.triggers.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text('TRIGGERS',
                    style: OutrideType.section(11)
                        .copyWith(color: OutrideColors.accent)),
                Text(pack.manifest.triggers.join(' · '),
                    style: const TextStyle(
                        color: OutrideColors.onDark, fontSize: 12)),
              ],
              const SizedBox(height: 10),
              Text('PLAYBOOK TEXT',
                  style: OutrideType.section(11)
                      .copyWith(color: OutrideColors.accent)),
              Text(pack.body,
                  style: const TextStyle(
                      color: OutrideColors.onDark, fontSize: 12)),
              const SizedBox(height: 10),
              Text(
                'Source: ${pack.source.isEmpty ? 'unknown' : pack.source}\n'
                'SHA-256: ${pack.sha256.isEmpty ? 'n/a' : pack.sha256}',
                style: const TextStyle(
                    color: OutrideColors.muted, fontSize: 11),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('CANCEL'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: OutrideColors.accent,
              foregroundColor: Colors.black,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(growth.isEmpty ? 'INSTALL' : 'APPROVE + INSTALL'),
          ),
        ],
      ),
    );
    if (approved != true) return;
    final SkillInstallResult result;
    try {
      result = await _store.install(
      pack,
        approvePermissionGrowth: growth.isNotEmpty,
      );
    } on SkillValidationException catch (e) {
      _say('Install refused:\n${e.errors.join('\n')}');
      return;
    }
    if (result.needsReapproval) {
      _say('Update needs re-approval: ${result.permissionGrowth.join('; ')}');
      return;
    }
    // Swap into the live routing index.
    _engine.packs.removeWhere((p) => p.name == pack.name && !p.firstParty);
    _engine.packs.add(result.pack);
    _say('${result.isUpdate ? 'Updated' : 'Installed'} ${pack.name} '
        'v${pack.version}.');
    await _refreshPending();
    if (mounted) setState(() {});
  }

  Future<void> _reviewPath(String path) async {
    try {
      final pack = await _store.validatePath(path);
      await _reviewPack(pack);
    } on SkillValidationException catch (e) {
      _say('Pack rejected:\n${e.errors.join('\n')}');
    } catch (e) {
      _say('Could not read that pack: $e');
    }
  }

  Future<void> _reviewExample(String name) async {
    try {
      final files = <String, List<int>>{};
      for (final rel in exampleSkillAssets[name]!) {
        final data =
            await rootBundle.load('assets/example-skills/$name/$rel');
        files[rel] = data.buffer.asUint8List();
      }
      final pack = validateSkillPackFiles(
        files,
        folderName: name,
        source: 'bundled example',
        sha256: SkillsStore.sha256Hex(files['SKILL.md']!),
      );
      await _reviewPack(pack);
    } on SkillValidationException catch (e) {
      _say('Example pack rejected:\n${e.errors.join('\n')}');
    } catch (e) {
      _say('Could not load example: $e');
    }
  }

  // ------------------------------------------------------------
  // Pack actions.
  // ------------------------------------------------------------

  Future<void> _togglePack(SkillPack pack, bool enabled) async {
    pack.enabled = enabled;
    if (!enabled) {
      _engine.cancelStagedFor(pack.name);
      widget.onPackRevoked?.call(pack.name);
    }
    if (pack.firstParty) {
      final disabled = _engine.packs
          .where((p) => p.firstParty && !p.enabled)
          .map((p) => p.name)
          .toSet();
      await _store.saveDisabledBuiltins(disabled);
    } else {
      await _store.setEnabled(pack.name, enabled);
    }
    if (mounted) setState(() {});
  }

  Future<void> _uninstall(SkillPack pack) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: OutrideColors.surface,
        title: Text('Uninstall ${pack.name}?',
            style: const TextStyle(color: OutrideColors.onDark)),
        content: const Text(
          'The pack files are removed. This cannot be undone, '
          'but the pack can be reinstalled from its file.',
          style: TextStyle(color: OutrideColors.onDark),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('CANCEL')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: OutrideColors.accent,
              foregroundColor: Colors.black,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('UNINSTALL'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _store.uninstall(pack.name);
    _engine.cancelStagedFor(pack.name);
    widget.onPackRevoked?.call(pack.name);
    _engine.packs.remove(pack);
    if (_engine.activePack == pack) _engine.activePack = null;
    _say('Uninstalled ${pack.name}.');
    await _refreshPending();
    if (mounted) setState(() {});
  }

  Future<void> _export(SkillPack pack) async {
    try {
      final file = await _store.exportPack(pack.name);
      _say('Exported to ${file.path} — share that file with '
          'another operator to duplicate the skill.');
    } catch (e) {
      _say('Export failed: $e');
    }
  }

  // ------------------------------------------------------------
  // Memory editing (human tap = confirmation).
  // ------------------------------------------------------------

  Future<void> _saveMemory() async {
    await _store.saveMemory(_engine.memory);
    if (mounted) setState(() {});
  }

  Future<void> _editProfileEntry(String key, String value) async {
    final controller = TextEditingController(text: value);
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: OutrideColors.surface,
        title: Text('Edit "$key"',
            style: const TextStyle(color: OutrideColors.onDark)),
        content: TextField(
          controller: controller,
          style: const TextStyle(color: OutrideColors.onDark),
          decoration: const InputDecoration(
            hintText: 'Value',
            hintStyle: TextStyle(color: OutrideColors.muted),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('CANCEL')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: OutrideColors.accent,
              foregroundColor: Colors.black,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('SAVE'),
          ),
        ],
      ),
    );
    if (saved == true && controller.text.trim().isNotEmpty) {
      _engine.memory.profile[key] = controller.text.trim();
      await _saveMemory();
    }
    controller.dispose();
  }

  // ------------------------------------------------------------
  // Build.
  // ------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final builtins = _engine.packs.where((p) => p.firstParty).toList();
    final userPacks = _engine.packs.where((p) => !p.firstParty).toList();
    return Scaffold(
      backgroundColor: OutrideColors.background,
      appBar: AppBar(
        backgroundColor: OutrideColors.surface,
        title: const Text('AI SKILLS'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          if (_status != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: OutridePanel(
                child: Text(_status!,
                    style: const TextStyle(
                        color: OutrideColors.onDark, fontSize: 13)),
              ),
            ),
          if (_store.lastInvalid.isNotEmpty) ...[
            _sectionTitle('REFUSED PACKS (NEED RE-REVIEW)'),
            for (final problem in _store.lastInvalid)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('• $problem',
                    style: const TextStyle(
                        color: OutrideColors.red, fontSize: 12)),
              ),
          ],
          _sectionTitle('BUILT-IN SKILLS'),
          for (final pack in builtins) _packTile(pack),
          _sectionTitle('YOUR SKILL PACKS'),
          if (userPacks.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'No user packs installed. Install an example '
                'below, import a .outride-skill file by path, or '
                'drop one into the skills folder in app documents '
                '— it will appear here for review. Nothing '
                'installs without your approval.',
                style:
                    TextStyle(color: OutrideColors.muted, fontSize: 13),
              ),
            ),
          for (final pack in userPacks) _packTile(pack),
          if (_pending.isNotEmpty) ...[
            _sectionTitle('WAITING FOR REVIEW (SKILLS FOLDER)'),
            for (final pending in _pending)
              ListTile(
                title: Text(pending.displayName,
                    style:
                        const TextStyle(color: OutrideColors.onDark)),
                subtitle: Text(pending.path,
                    style: const TextStyle(
                        color: OutrideColors.muted, fontSize: 11)),
                trailing: TextButton(
                  onPressed: () => unawaited(_reviewPath(pending.path)),
                  child: const Text('REVIEW'),
                ),
              ),
          ],
          _sectionTitle('INSTALL'),
          Wrap(
            spacing: 8,
            children: [
              for (final name in exampleSkillAssets.keys)
                OutlinedButton(
                  onPressed: () => unawaited(_reviewExample(name)),
                  child: Text('EXAMPLE: $name'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _pathController,
                  style: const TextStyle(color: OutrideColors.onDark),
                  decoration: const InputDecoration(
                    hintText: 'Path to .outride-skill file or pack folder',
                    hintStyle: TextStyle(color: OutrideColors.muted),
                  ),
                ),
              ),
              TextButton(
                onPressed: () {
                  final path = _pathController.text.trim();
                  if (path.isNotEmpty) unawaited(_reviewPath(path));
                },
                child: const Text('REVIEW'),
              ),
            ],
          ),
          _sectionTitle('OPERATOR MEMORY'),
          const Text(
            'Pinned profile is shown to the AI each turn. Log '
            'notes are searchable ("search memory for ..."). '
            'Chat saves always ask first; edits here are direct.',
            style: TextStyle(color: OutrideColors.muted, fontSize: 12),
          ),
          for (final e in _engine.memory.profile.entries)
            ListTile(
              title: Text('${e.key}: ${e.value}',
                  style: const TextStyle(color: OutrideColors.onDark)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: const Icon(Icons.edit,
                        size: 18, color: OutrideColors.accent),
                    onPressed: () =>
                        unawaited(_editProfileEntry(e.key, e.value)),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete,
                        size: 18, color: OutrideColors.red),
                    onPressed: () async {
                      _engine.memory.profile.remove(e.key);
                      await _saveMemory();
                    },
                  ),
                ],
              ),
            ),
          for (final entry in _engine.memory.log.reversed.take(20))
            ListTile(
              title: Text(entry.text,
                  style: const TextStyle(color: OutrideColors.onDark)),
              subtitle: Text(
                '${entry.timestamp.year}-'
                '${entry.timestamp.month.toString().padLeft(2, '0')}-'
                '${entry.timestamp.day.toString().padLeft(2, '0')}',
                style: const TextStyle(
                    color: OutrideColors.muted, fontSize: 11),
              ),
              trailing: IconButton(
                icon: const Icon(Icons.delete,
                    size: 18, color: OutrideColors.red),
                onPressed: () async {
                  _engine.memory.log
                      .removeWhere((m) => m.id == entry.id);
                  await _saveMemory();
                },
              ),
            ),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _noteController,
                  style: const TextStyle(color: OutrideColors.onDark),
                  decoration: const InputDecoration(
                    hintText: 'Add a log note',
                    hintStyle: TextStyle(color: OutrideColors.muted),
                  ),
                ),
              ),
              TextButton(
                onPressed: () async {
                  final text = _noteController.text.trim();
                  if (text.isEmpty) return;
                  _engine.memory.log.add(MemoryLogEntry(
                    id: 'mem-${DateTime.now().microsecondsSinceEpoch}',
                    timestamp: DateTime.now(),
                    text: text,
                  ));
                  _noteController.clear();
                  await _saveMemory();
                },
                child: const Text('ADD'),
              ),
            ],
          ),
          const SizedBox(height: 24),
          const Text(
            'A skill can only recombine powers Outride already '
            'grants. No pack can add actions, suppress a '
            'detection, or override the defensive-only boundary '
            '— that lives in the app, not in skill text.',
            style: TextStyle(color: OutrideColors.muted, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 16, 0, 8),
        child: Text(text,
            style: OutrideType.section(11)
                .copyWith(color: OutrideColors.accent)),
      );

  Widget _packTile(SkillPack pack) {
    final lastUsed = pack.lastUsed;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: OutridePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${pack.name} v${pack.version}',
                  style: const TextStyle(
                    color: OutrideColors.onDark,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Switch(
                value: pack.enabled,
                activeThumbColor: OutrideColors.accent,
                onChanged: (v) => unawaited(_togglePack(pack, v)),
              ),
            ],
          ),
          Text(
            '${pack.author} · ${pack.manifest.license} · '
            '${pack.firstParty ? 'Outride built-in' : 'NOT SIGNED BY OUTRIDE'}'
            '${lastUsed != null ? ' · last used ${lastUsed.year}-${lastUsed.month.toString().padLeft(2, '0')}-${lastUsed.day.toString().padLeft(2, '0')}' : ''}',
            style: TextStyle(
              color: pack.firstParty
                  ? OutrideColors.muted
                  : OutrideColors.amber,
              fontSize: 11,
            ),
          ),
          const SizedBox(height: 4),
          Text(pack.manifest.description,
              style: const TextStyle(
                  color: OutrideColors.onDark, fontSize: 13)),
          Material(
            color: Colors.transparent,
            child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('Permissions & provenance',
                style: TextStyle(
                    color: OutrideColors.accent, fontSize: 12)),
            children: [
              for (final line in skillPermissionLines(pack))
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text('• $line',
                      style: TextStyle(
                        color: line.startsWith('CODE EXECUTION')
                            ? OutrideColors.red
                            : OutrideColors.onDark,
                        fontSize: 12,
                      )),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Source: ${pack.source.isEmpty ? 'built-in' : pack.source}'
                  '${pack.sha256.isEmpty ? '' : '\nSHA-256: ${pack.sha256}'}',
                  style: const TextStyle(
                      color: OutrideColors.muted, fontSize: 11),
                ),
              ),
              if (!pack.firstParty)
                Row(
                  children: [
                    TextButton(
                      onPressed: () => unawaited(_export(pack)),
                      child: const Text('EXPORT'),
                    ),
                    TextButton(
                      onPressed: () => unawaited(_uninstall(pack)),
                      child: const Text('UNINSTALL',
                          style: TextStyle(color: OutrideColors.red)),
                    ),
                  ],
                ),
            ],
            ),
          ),
        ],
      ),
      ),
    );
  }
}

