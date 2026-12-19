/// File-backed skill pack store + operator memory persistence
/// (Dec 11, 2026).
///
/// Layout under the app documents directory:
///   skills/<name>/SKILL.md (+ references/, examples.json)
///   skills_registry.json     enabled/provenance/last-used
///   skills/*.outride-skill   dropped packs awaiting review
///                            (the watched folder: anything in
///                            skills/ that is not installed yet
///                            shows up as a pending import)
///   operator_memory.json     pinned profile
///   operator_log.jsonl       append-only memory log
///   skill_actions.jsonl      skill-triggered action log
///
/// Install is validate-then-write: a pack that fails validation
/// never touches disk. Updates that grow permissions require
/// explicit re-approval ([SkillInstallResult.needsReapproval])
/// and are not written until approved. Uninstall removes the
/// folder and the registry entry. Export zips the installed
/// folder back into a shareable .outride-skill.
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import 'chat_harness.dart';
import 'chat_skill_handlers.dart';
import 'chat_skills.dart';

class SkillInstallResult {
  const SkillInstallResult({
    required this.pack,
    this.needsReapproval = false,
    this.permissionGrowth = const [],
    this.isUpdate = false,
  });
  final SkillPack pack;

  /// True when this is an update whose permissions grow and the
  /// caller has not approved yet — nothing was written.
  final bool needsReapproval;
  final List<String> permissionGrowth;
  final bool isUpdate;
}

/// A dropped pack in the watched folder awaiting install review.
class PendingSkillImport {
  const PendingSkillImport({
    required this.path,
    required this.displayName,
  });
  final String path;
  final String displayName;
}

class SkillsStore {
  SkillsStore(this.dir);

  /// Invalid/tampered packs found at last load, for the UI.
  List<String> lastInvalid = [];

  /// Serializes registry/memory writes so concurrent saves
  /// cannot interleave into a torn file.
  Future<void> _writeQueue = Future.value();

  Future<void> _serialized(Future<void> Function() write) {
    final run = _writeQueue.then((_) => write());
    _writeQueue = run.catchError((_) {});
    return run;
  }

  /// Atomic write: tmp file + rename, so a crash mid-write
  /// leaves the old file, never a half-written one.
  Future<void> _writeAtomic(File file, String contents) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(contents, flush: true);
    await tmp.rename(file.path);
  }

  static bool isValidPackName(String name) =>
      RegExp(r'^[a-z0-9][a-z0-9-]{0,63}$').hasMatch(name);

  static Future<SkillsStore> load() async {
    final dir = await getApplicationDocumentsDirectory();
    return SkillsStore(dir);
  }

  final Directory dir;

  Directory get skillsDir => Directory('${dir.path}/skills');
  File get _registryFile => File('${dir.path}/skills_registry.json');
  File get _profileFile => File('${dir.path}/operator_memory.json');
  File get _logFile => File('${dir.path}/operator_log.jsonl');
  File get _actionLogFile => File('${dir.path}/skill_actions.jsonl');

  static String sha256Hex(List<int> bytes) =>
      sha256.convert(bytes).toString();

  // --------------------------------------------------------------
  // Reading pack bytes (zip / folder) into validated packs.
  // --------------------------------------------------------------

  /// Validate pack bytes from a .outride-skill / .zip file.
  /// Zip-slip, entry-count, and uncompressed-size guards run
  /// before any entry content is trusted.
  SkillPack validateZipBytes(List<int> bytes, {String source = ''}) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      throw SkillValidationException(
          ['That file is not a readable zip (.outride-skill) pack.']);
    }
    if (archive.length > skillMaxFiles) {
      throw SkillValidationException([
        'Pack has ${archive.length} entries; the cap is $skillMaxFiles.'
      ]);
    }
    // Pre-checks from entry headers BEFORE decompressing any
    // content: symlinks/hardlinks reject, declared uncompressed
    // sizes must fit the pack cap (zip-bomb fence).
    var declaredTotal = 0;
    for (final entry in archive) {
      if (entry.isSymbolicLink || entry.isHardLink) {
        throw SkillValidationException([
          'Pack entry "${entry.name}" is a link — packs are '
              'plain files only.'
        ]);
      }
      if (entry.size > skillPackMaxBytes) {
        throw SkillValidationException([
          'Pack entry "${entry.name}" declares ${entry.size} '
              'bytes; the cap is $skillPackMaxBytes.'
        ]);
      }
      declaredTotal += entry.size;
      if (declaredTotal > skillPackMaxBytes) {
        throw SkillValidationException([
          'Pack declares $declaredTotal uncompressed bytes; the '
              'cap is $skillPackMaxBytes.'
        ]);
      }
    }
    final files = <String, List<int>>{};
    var total = 0;
    // A zip may wrap everything in one top folder named after
    // the skill; strip a single common prefix.
    final names = archive
        .where((f) => f.isFile)
        .map((f) => f.name.replaceAll('\\', '/'))
        .toList();
    String? prefix;
    if (names.isNotEmpty && !names.contains('SKILL.md')) {
      final first = names.first.split('/').first;
      if (names.every((n) => n.startsWith('$first/'))) {
        prefix = '$first/';
      }
    }
    for (final entry in archive) {
      if (!entry.isFile) continue;
      var name = entry.name.replaceAll('\\', '/');
      if (prefix != null && name.startsWith(prefix)) {
        name = name.substring(prefix.length);
      }
      total += entry.size;
      if (total > skillPackMaxBytes * 2) {
        throw SkillValidationException([
          'Pack uncompressed size exceeds the cap — refusing to '
              'unpack further.'
        ]);
      }
      files[name] = entry.content as List<int>;
    }
    return validateSkillPackFiles(
      files,
      folderName: prefix?.replaceAll('/', ''),
      source: source,
      sha256: sha256Hex(bytes),
    );
  }

  /// Canonical hash of an installed pack's files: sorted
  /// relative paths + lengths + bytes. Recorded at install as
  /// `content_sha256` and re-compared at every load, so ANY
  /// on-disk edit after install — body, triggers, examples,
  /// references, an added file — is a tamper refusal, not
  /// just a permissions change.
  static String contentSha256(Map<String, List<int>> files) {
    final keys = files.keys.toList()..sort();
    final bytes = <int>[];
    for (final k in keys) {
      bytes
        ..addAll(utf8.encode(k))
        ..add(0)
        ..addAll(utf8.encode('${files[k]!.length}'))
        ..add(0)
        ..addAll(files[k]!)
        ..add(0);
    }
    return sha256Hex(bytes);
  }

  Future<Map<String, List<int>>> _readFolderFiles(
      Directory folder) async {
    final files = <String, List<int>>{};
    await for (final entity in folder.list(recursive: true)) {
      if (entity is! File) continue;
      final rel = entity.path
          .substring(folder.path.length)
          .replaceAll('\\', '/')
          .replaceFirst(RegExp(r'^/'), '');
      files[rel] = await entity.readAsBytes();
      if (files.length > skillMaxFiles) break;
    }
    return files;
  }

  /// Validate a pack folder on disk.
  Future<SkillPack> validateFolder(Directory folder) async {
    final files = await _readFolderFiles(folder);
    final folderName = folder.path
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty)
        .last;
    final skillMd = files['SKILL.md'] ?? const <int>[];
    return validateSkillPackFiles(
      files,
      folderName: folderName,
      source: folder.path,
      sha256: sha256Hex(skillMd),
    );
  }

  /// Validate whatever [path] points at (zip file or folder).
  Future<SkillPack> validatePath(String path) async {
    final type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.directory) {
      return validateFolder(Directory(path));
    }
    if (type == FileSystemEntityType.file) {
      final bytes = await File(path).readAsBytes();
      return validateZipBytes(bytes, source: path);
    }
    throw SkillValidationException(['Nothing found at "$path".']);
  }

  // --------------------------------------------------------------
  // Registry.
  // --------------------------------------------------------------

  /// Registry read. A corrupt registry FAILS CLOSED: returns
  /// null and records why, so no pack loads on a guess. A
  /// missing registry is simply "nothing installed".
  Future<Map<String, dynamic>?> _readRegistry() async {
    try {
      if (!await _registryFile.exists()) return {};
      final decoded = jsonDecode(await _registryFile.readAsString());
      if (decoded is Map<String, dynamic>) return decoded;
      lastInvalid = ['skills_registry.json is corrupt (not an '
          'object) — no user packs loaded.'];
      return null;
    } catch (e) {
      lastInvalid = ['skills_registry.json is corrupt ($e) — '
          'no user packs loaded.'];
      return null;
    }
  }

  Future<void> _writeRegistry(Map<String, dynamic> registry) =>
      _serialized(() => _writeAtomic(_registryFile, jsonEncode(registry)));

  /// Load installed user packs — REGISTRY-RECORDED packs only,
  /// whose on-disk manifest still matches what was approved at
  /// install (permissions recorded in the registry). A folder
  /// dropped into skills/ is a pending import, never an
  /// auto-install. A hand-edited installed pack (e.g. adding
  /// code_exec + run_dart to SKILL.md) no longer matches the
  /// registry and is refused as tampered, surfaced in
  /// [lastInvalid] and the returned invalid list for re-review.
  Future<({List<SkillPack> packs, List<String> invalid})>
      loadInstalled() async {
    final packs = <SkillPack>[];
    final invalid = <String>[];
    final registry = await _readRegistry();
    if (registry == null) {
      return (packs: packs, invalid: List.of(lastInvalid));
    }
    for (final entry in registry.entries) {
      final name = entry.key;
      if (name.startsWith('_')) continue;
      if (!isValidPackName(name) || builtinSkillNames.contains(name)) {
        invalid.add('Registry entry "$name" is not a valid user '
            'pack name — skipped.');
        continue;
      }
      final record = entry.value;
      if (record is! Map) {
        invalid.add('Registry entry "$name" is corrupt — skipped.');
        continue;
      }
      final packDir = Directory('${skillsDir.path}/$name');
      if (!await packDir.exists()) {
        invalid.add('Installed pack "$name" is missing from disk.');
        continue;
      }
      try {
        final pack = await validateFolder(packDir);
        // Fail closed on an incomplete registry record: a
        // record without the approved permissions (or without
        // the install-time content hash) proves nothing about
        // what was reviewed, so the pack does not load on a
        // guess — reinstall through install review.
        final recorded = record['permissions'];
        final recordedHash = record['content_sha256'];
        if (recorded is! Map ||
            recordedHash is! String ||
            recordedHash.isEmpty) {
          invalid.add('Pack "$name" has an incomplete registry '
              'record (no approved permissions / content hash) '
              '— refused. Reinstall it through install review.');
          continue;
        }
        // Tamper check 1: every installed file byte-for-byte
        // (body, triggers, examples, references).
        final onDisk = await _readFolderFiles(packDir);
        if (contentSha256(onDisk) != recordedHash) {
          invalid.add('Pack "$name" was changed on disk after '
              'install (content no longer matches the recorded '
              'SHA-256) — refused. Reinstall it through '
              'install review.');
          continue;
        }
        // Tamper check 2: permissions on disk must equal the
        // permissions approved at install (kept alongside the
        // hash so the refusal can name the drift class).
        Set<String> stringSet(Object? v) =>
            v is List ? v.map((e) => '$e').toSet() : <String>{};
        final approved = SkillPermissions(
          actions: stringSet(recorded['actions']),
          settings: stringSet(recorded['settings']),
          data: stringSet(recorded['data']).toList(),
          network: recorded['network'] is String
              ? recorded['network'] as String
              : 'none',
          codeExec: recorded['code_exec'] == true,
        );
        SkillPack approvedPack() => SkillPack(
              manifest: SkillManifest(
                name: name,
                description: pack.manifest.description,
                version: pack.version,
                author: pack.author,
                license: pack.manifest.license,
                permissions: approved,
              ),
              body: pack.body,
              references: pack.references,
              examples: pack.examples,
            );
        final growth = skillPermissionGrowth(approvedPack(), pack);
        final shrunk = skillPermissionGrowth(pack, approvedPack());
        if (growth.isNotEmpty || shrunk.isNotEmpty) {
          invalid.add('Pack "$name" was changed on disk after '
              'install (permissions no longer match what was '
              'approved) — refused. Reinstall it through '
              'install review.');
          continue;
        }
        pack.enabled = record['enabled'] != false;
        final lastUsed = record['last_used'] as String?;
        pack.lastUsed =
            lastUsed == null ? null : DateTime.tryParse(lastUsed);
        packs.add(pack);
      } on SkillValidationException catch (e) {
        invalid.add('${packDir.path}: ${e.errors.first}');
      } catch (e) {
        invalid.add('${packDir.path}: $e');
      }
    }
    packs.sort((a, b) => a.name.compareTo(b.name));
    lastInvalid = invalid;
    return (packs: packs, invalid: invalid);
  }

  /// Disabled built-in names persist in the registry under a
  /// reserved key so a disabled built-in stays disabled.
  Future<Set<String>> loadDisabledBuiltins() async {
    final registry = await _readRegistry() ?? {};
    final raw = registry['_disabled_builtins'];
    if (raw is List) return raw.map((e) => '$e').toSet();
    return {};
  }

  Future<void> saveDisabledBuiltins(Set<String> names) async {
    final registry = await _readRegistry() ?? {};
    registry['_disabled_builtins'] = names.toList()..sort();
    await _writeRegistry(registry);
  }

  // --------------------------------------------------------------
  // Install / update / uninstall / export.
  // --------------------------------------------------------------

  /// Install a validated pack. When a pack of the same name is
  /// already installed and the new one grows permissions, the
  /// install is refused (needsReapproval) unless
  /// [approvePermissionGrowth] is true — the review screen shows
  /// the diff and the operator decides.
  Future<SkillInstallResult> install(
    SkillPack pack, {
    Map<String, List<int>>? files,
    bool approvePermissionGrowth = false,
  }) async {
    if (builtinSkillNames.contains(pack.name)) {
      throw SkillValidationException([
        '"${pack.name}" is a built-in skill name — user packs '
            'may not shadow built-ins. Rename the pack.'
      ]);
    }
    if (!isValidPackName(pack.name)) {
      throw SkillValidationException(
          ['Invalid skill name "${pack.name}".']);
    }
    final existing = await _installedPack(pack.name);
    final isUpdate = existing != null;
    if (existing != null) {
      final growth = skillPermissionGrowth(existing, pack);
      if (growth.isNotEmpty && !approvePermissionGrowth) {
        return SkillInstallResult(
          pack: pack,
          needsReapproval: true,
          permissionGrowth: growth,
          isUpdate: true,
        );
      }
    }
    final packDir = Directory('${skillsDir.path}/${pack.name}');
    if (await packDir.exists()) {
      await packDir.delete(recursive: true);
    }
    await packDir.create(recursive: true);
    final toWrite = files ?? packFiles(pack);
    for (final e in toWrite.entries) {
      final file = File('${packDir.path}/${e.key}');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(e.value);
    }
    final registry = await _readRegistry() ?? {};
    final prior = registry[pack.name];
    registry[pack.name] = {
      'version': pack.version,
      'author': pack.author,
      'sha256': pack.sha256,
      // Hash of the files actually written, re-compared at
      // every load (see loadInstalled tamper check).
      'content_sha256': contentSha256(toWrite),
      'source': pack.source,
      'enabled': prior is Map ? prior['enabled'] != false : true,
      'permissions': pack.manifest.permissions.toJson(),
      'installed_at': DateTime.now().toIso8601String(),
      if (prior is Map && prior['last_used'] != null)
        'last_used': prior['last_used'],
    };
    await _writeRegistry(registry);
    pack.enabled =
        (registry[pack.name] as Map)['enabled'] != false;
    return SkillInstallResult(pack: pack, isUpdate: isUpdate);
  }

  Future<SkillPack?> _installedPack(String name) async {
    final packDir = Directory('${skillsDir.path}/$name');
    if (!await packDir.exists()) return null;
    try {
      return await validateFolder(packDir);
    } catch (_) {
      return null;
    }
  }

  /// Reconstruct pack files from a validated pack (for installs
  /// that arrived as bytes and were already validated, the
  /// caller may pass the original files instead; reconstruction
  /// is exact for SKILL.md semantics but reformats frontmatter).
  Map<String, List<int>> packFiles(SkillPack pack) {
    final m = pack.manifest;
    final p = m.permissions;
    String listOf(Iterable<String> items) =>
        '[${items.join(', ')}]';
    final md = StringBuffer()
      ..writeln('---')
      ..writeln('name: ${m.name}')
      ..writeln('description: ${m.description}')
      ..writeln('version: ${m.version}')
      ..writeln('author: ${m.author}')
      ..writeln('license: ${m.license}');
    if (m.minOutride != null) md.writeln('min_outride: ${m.minOutride}');
    if (m.triggers.isNotEmpty) {
      md.writeln('triggers: ${listOf(m.triggers)}');
    }
    md
      ..writeln('permissions:')
      ..writeln('  actions: ${listOf(p.actions.toList()..sort())}')
      ..writeln('  settings: ${listOf(p.settings.toList()..sort())}')
      ..writeln('  data: ${listOf(p.data)}')
      ..writeln('  network: ${p.network}')
      ..writeln('  code_exec: ${p.codeExec}')
      ..writeln('---')
      ..writeln()
      ..writeln(pack.body);
    final files = <String, List<int>>{
      'SKILL.md': utf8.encode(md.toString()),
    };
    for (final e in pack.references.entries) {
      files[e.key] = utf8.encode(e.value);
    }
    if (pack.examples.isNotEmpty) {
      files['examples.json'] = utf8.encode(jsonEncode([
        for (final e in pack.examples)
          {'phrase': e.phrase, 'action': e.action.toJson()},
      ]));
    }
    return files;
  }

  Future<void> setEnabled(String name, bool enabled) async {
    if (!isValidPackName(name)) return;
    final registry = await _readRegistry() ?? {};
    final entry = registry[name];
    if (entry is Map<String, dynamic>) {
      entry['enabled'] = enabled;
    } else {
      // Never mint a bare record: it would fail closed at load
      // (no approved permissions) and look like tampering.
      return;
    }
    await _writeRegistry(registry);
  }

  Future<void> touchLastUsed(String name, DateTime when) async {
    if (!isValidPackName(name)) return;
    final registry = await _readRegistry() ?? {};
    final entry = registry[name];
    if (entry is Map<String, dynamic>) {
      entry['last_used'] = when.toIso8601String();
      await _writeRegistry(registry);
    }
  }

  Future<bool> uninstall(String name) async {
    if (!isValidPackName(name)) return false;
    final packDir = Directory('${skillsDir.path}/$name');
    var removed = false;
    if (await packDir.exists()) {
      await packDir.delete(recursive: true);
      removed = true;
    }
    final registry = await _readRegistry() ?? {};
    if (registry.remove(name) != null) {
      await _writeRegistry(registry);
      removed = true;
    }
    return removed;
  }

  /// Zip an installed pack for sharing. Returns the file written
  /// under skills-exports/.
  Future<File> exportPack(String name) async {
    if (!isValidPackName(name)) {
      throw SkillValidationException(['Invalid skill name "$name".']);
    }
    final packDir = Directory('${skillsDir.path}/$name');
    if (!await packDir.exists()) {
      throw SkillValidationException(
          ['Skill "$name" is not installed.']);
    }
    final archive = Archive();
    await for (final entity in packDir.list(recursive: true)) {
      if (entity is! File) continue;
      final rel = entity.path
          .substring(packDir.path.length)
          .replaceAll('\\', '/')
          .replaceFirst(RegExp(r'^/'), '');
      final bytes = await entity.readAsBytes();
      archive.addFile(ArchiveFile('$name/$rel', bytes.length, bytes));
    }
    final zipBytes = ZipEncoder().encode(archive);
    final exportDir = Directory('${dir.path}/skills-exports');
    await exportDir.create(recursive: true);
    final out = File('${exportDir.path}/$name.outride-skill');
    await out.writeAsBytes(zipBytes);
    return out;
  }

  // --------------------------------------------------------------
  // Watched folder: dropped packs awaiting review.
  // --------------------------------------------------------------

  /// .outride-skill/.zip files (or pack folders not yet
  /// installed) sitting in skills/. Installed pack folders are
  /// not pending. Nothing auto-installs — review first, always.
  Future<List<PendingSkillImport>> pendingImports(
      Set<String> installedNames) async {
    final pending = <PendingSkillImport>[];
    if (!await skillsDir.exists()) return pending;
    await for (final entity in skillsDir.list()) {
      final name = entity.path
          .replaceAll('\\', '/')
          .split('/')
          .where((s) => s.isNotEmpty)
          .last;
      if (entity is File &&
          (name.endsWith('.outride-skill') || name.endsWith('.zip'))) {
        pending.add(PendingSkillImport(path: entity.path, displayName: name));
      } else if (entity is Directory && !installedNames.contains(name)) {
        if (await File('${entity.path}/SKILL.md').exists()) {
          pending.add(
              PendingSkillImport(path: entity.path, displayName: name));
        }
      }
    }
    pending.sort((a, b) => a.displayName.compareTo(b.displayName));
    return pending;
  }

  // --------------------------------------------------------------
  // Operator memory + skill action log.
  // --------------------------------------------------------------

  Future<OperatorMemory> loadMemory() async {
    var profile = <String, dynamic>{};
    try {
      if (await _profileFile.exists()) {
        final decoded = jsonDecode(await _profileFile.readAsString());
        if (decoded is Map<String, dynamic>) profile = decoded;
      }
    } catch (_) {}
    final log = <MemoryLogEntry>[];
    try {
      if (await _logFile.exists()) {
        for (final line in await _logFile.readAsLines()) {
          if (line.trim().isEmpty) continue;
          try {
            log.add(MemoryLogEntry.fromJson(
                jsonDecode(line) as Map<String, dynamic>));
          } catch (_) {
            // One corrupt line never kills the log.
          }
        }
      }
    } catch (_) {}
    return OperatorMemory.fromJson(profile, log);
  }

  /// Persist profile + log. The log file is rewritten from the
  /// in-memory list so explicit deletions stick; appends remain
  /// append-only in behaviour (nothing rewrites an entry).
  Future<void> saveMemory(OperatorMemory memory) =>
      _serialized(() async {
        await _writeAtomic(
            _profileFile, jsonEncode(memory.profileToJson()));
        final buf = StringBuffer();
        for (final entry in memory.log) {
          buf.writeln(jsonEncode(entry.toJson()));
        }
        await _writeAtomic(_logFile, buf.toString());
      });

  /// Audit events that are not actions: gate refusals,
  /// ambiguous routes, invocation misses.
  Future<void> appendSkillEvent(SkillPack? pack, String event) async {
    try {
      await _actionLogFile.writeAsString(
        '${jsonEncode({
              'ts': DateTime.now().toIso8601String(),
              'skill': pack?.name,
              'version': pack?.version,
              'event': event,
            })}\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  /// Skill-triggered action log: pack name+version per action.
  Future<void> appendSkillAction(SkillPack pack, JevAction action) async {
    try {
      await _actionLogFile.writeAsString(
        '${jsonEncode({
              'ts': DateTime.now().toIso8601String(),
              'skill': pack.name,
              'version': pack.version,
              'first_party': pack.firstParty,
              'action': action.name,
            })}\n',
        mode: FileMode.append,
      );
    } catch (_) {
      // Logging must never break the turn.
    }
  }
}
