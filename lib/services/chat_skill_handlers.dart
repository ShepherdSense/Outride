/// Built-in micro-skills + deterministic skill handlers
/// (Dec 11, 2026). The five approved skills:
///
/// 1. alert-triage — tiered verdict + what-to-check-next from
///    live state. Harness-written facts, like `explain`; the
///    model never invents a contact.
/// 2. device-troubleshooting — Silvus / Meshtastic / CoT / Fetch
///    / GPS playbooks: classify → check → fix → verify, mapping
///    to existing actions/settings. Read-only advice; changes
///    still go through their own confirmed actions.
/// 3. manual-answers — local RAG over distilled operator-English
///    manual chunks (assets/manual_chunks.json), cite-or-abstain.
///    Retrieval is TF-IDF in Dart: at ~30 chunks an embedding
///    model download (~33 MB bge-small) buys nothing measurable
///    and costs a provisioning path; exact-term matching is also
///    what manual questions need (setting names, error words).
///    Documented deviation from the plan's bge suggestion —
///    revisit if the chunk count grows past a few hundred.
/// 4. guided-checklists — Dart-sequenced steps with checkpoints;
///    action steps dispatch existing validated Jev actions
///    through the controller's confirm flow, verify steps read
///    live state and report pass/fail honestly.
/// 5. operator-memory — pinned profile + append-only searchable
///    log. Writes are confirm-gated; editable/deletable in the
///    Skills screen.
///
/// Deterministic handlers answer directly (no model needed, works
/// with Qwen absent). When no handler fires, the routed skill's
/// body is injected into the model turn instead — same router,
/// same gate either way.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'chat_harness.dart';
import 'chat_skills.dart';

// ------------------------------------------------------------------
// Built-in pack definitions.
// ------------------------------------------------------------------

SkillPack _builtin({
  required String name,
  required String description,
  required List<String> triggers,
  required Set<String> actions,
  Set<String> settings = const {},
  String network = 'none',
  required String body,
}) =>
    SkillPack(
      manifest: SkillManifest(
        name: name,
        description: description,
        version: '1.0.0',
        author: 'Outride',
        license: 'GPL-3.0',
        triggers: triggers,
        permissions: SkillPermissions(
            actions: actions, settings: settings, network: network),
      ),
      body: body,
      firstParty: true,
      source: 'built-in',
    );

/// Built-in skill names — user packs may not collide with
/// these (a pack named alert-triage would shadow routing and
/// the deterministic handlers).
const Set<String> builtinSkillNames = {
  'alert-triage',
  'device-troubleshooting',
  'manual-answers',
  'guided-checklists',
  'operator-memory',
};

/// The five built-in micro-skills. Bodies are playbooks for the
/// model path; deterministic handlers below cover the common
/// phrasings without the model.
List<SkillPack> builtinSkillPacks() => [
      _builtin(
        name: 'alert-triage',
        description:
            'Use when the operator asks about an alert, contact, '
            'track, or trip: explain that contact, is that real, '
            'should I worry, triage, walk me through that alert, '
            'how confident, what crossed, false alarm or real.',
        triggers: [
          'triage',
          'explain that contact',
          'is that real',
          'should i worry',
          'walk me through',
        ],
        actions: {
          JevActions.status,
          JevActions.explain,
          JevActions.chat,
          JevActions.correctLabel,
        },
        body: 'Walk the alert like a watch-stander. Facts come '
            'from the snapshot only: which link disturbed, dip '
            'depth, size estimate, AI disturbance class with '
            'confidence. Give a tiered verdict: REAL CROSSING '
            'LIKELY, UNCERTAIN, or LIKELY CLUTTER — never an '
            'identification. The classifier is synthetic-trained; '
            'say estimate. LIKELY NOISE never drops an alert. '
            'Always end with what to check next: other links, '
            'cooperative feeds, camera, whether it repeats. '
            'Tracking needs 3+ positioned nodes; with fewer, '
            'position/speed/heading are rough. If the operator '
            'corrects the label ("that was a bird"), emit '
            'correct_label. Never claim a distance, identity, or '
            'intent the snapshot does not carry.',
      ),
      _builtin(
        name: 'device-troubleshooting',
        description:
            'Use when a device or feed is broken: Silvus node '
            'won\'t connect, Meshtastic stale or silent, CoT not '
            'emitting or not received, Fetch ball silent, GPS '
            'origin wrong, radio offline, no links, troubleshoot, '
            'fix the connection.',
        triggers: [
          'troubleshoot',
          'not connecting',
          'won\'t connect',
          'wont connect',
          'stale',
          'not emitting',
          'fetch silent',
          'origin wrong',
          'no links',
        ],
        actions: {
          JevActions.status,
          JevActions.explain,
          JevActions.chat,
          JevActions.setRadioEnabled,
          JevActions.setSetting,
          JevActions.setGpsOriginHere,
        },
        settings: {
          'cot_emit_enabled',
          'cot_listen_enabled',
          'auto_connect_silvus_usb',
        },
        network: 'export',
        body: 'Classify first: which device, what symptom. Then '
            'check in order — power, same network/USB, listed on '
            'the home page, monitoring started — before suggesting '
            'any change. Silvus: USB auto-connect or same LAN; '
            'links form between nodes, one node alone makes no '
            'link. Meshtastic: minutes cadence is normal, it is '
            'the slow layer, never tripwire-grade; stale means '
            'check the node and broker connection. CoT: emit and '
            'listen are separate settings; multicast vs unicast '
            'must match the receiver. Fetch: ball awake, 915 MHz '
            'link, voice settings separate from detection. GPS '
            'origin wrong: re-mark origin here, needs a fix. '
            'Verify after every fix with status. Never invent a '
            'device that is not in the snapshot.',
      ),
      _builtin(
        name: 'manual-answers',
        description:
            'Use for how-do-I questions about Outride itself: '
            'how do I, how to, manual, what does this setting '
            'mean, where is the sensitivity setting, where is, '
            'instructions, setup help, what is the threshold, '
            'explain the feature.',
        triggers: ['how do i', 'how to', 'manual', 'what does'],
        actions: {
          JevActions.status,
          JevActions.explain,
          JevActions.chat,
        },
        body: 'Answer from the manual chunks provided, citing '
            'the source like [Manual: <section>]. If no chunk '
            'covers the question, say it is not in the manual — '
            'never invent a setting, port, or procedure. Keep '
            'answers operator-plain: what to tap or say, in '
            'order. Distinguish what chat can change from what '
            'needs the Settings screen.',
      ),
      _builtin(
        name: 'guided-checklists',
        description:
            'Use for step-by-step field procedures: perimeter '
            'bring-up checklist, shift change checklist, '
            'pre-mission checks, walk me through setup, guided '
            'setup, step by step.',
        triggers: [
          'checklist',
          'bring-up',
          'bring up the perimeter',
          'shift change',
          'pre-mission',
          'step by step',
        ],
        actions: {
          JevActions.startMonitoring,
          JevActions.setGpsOriginHere,
          JevActions.setSetting,
          JevActions.status,
          JevActions.explain,
          JevActions.chat,
        },
        settings: {'alerts_enabled'},
        body: 'One step at a time. State the step, why it '
            'matters, and what "done" looks like; wait for the '
            'operator before moving on. Action steps use the '
            'normal validated actions and confirmations — never '
            'batch changes. Verify steps read live status and '
            'report pass or fail honestly; a failed verify stops '
            'the checklist with the fix, it does not skip ahead.',
      ),
      _builtin(
        name: 'operator-memory',
        description:
            'Use when the operator asks to remember something, '
            'recall what was noted, search memory or the log, '
            'what did we see, callsign, preferences, open items, '
            'forget a note.',
        triggers: [
          'remember that',
          'remember my',
          'what do you remember',
          'search memory',
          'what did we see',
          'forget',
        ],
        actions: {
          JevActions.status,
          JevActions.explain,
          JevActions.chat,
        },
        body: 'Memory writes are confirm-gated: repeat back '
            'exactly what would be saved and wait for a yes. '
            'Profile facts (callsign, unit, preferences) are '
            'pinned; events and notes go to the searchable log. '
            'Recall answers cite the log entry date. Never '
            'invent a memory — if nothing matches, say so.',
      ),
    ];

// ------------------------------------------------------------------
// 1. Alert triage.
// ------------------------------------------------------------------

/// Tiered triage report from live state. Tiers are about the
/// DISTURBANCE, never an identification of what caused it.
String buildTriageReport({
  required ChatStatusSnapshot snapshot,
  required ClassifierVerdict? verdict,
  required double dipThresholdDb,
}) {
  final latest = snapshot.latestEvent;
  final buf = StringBuffer();
  if (latest == null) {
    buf.writeln('TRIAGE: NO CONTACT');
    buf.writeln(snapshot.polling
        ? 'Monitoring is running with ${snapshot.linkCount} '
            'link(s) watched; nothing has crossed a link hard '
            'enough to confirm an event.'
        : 'Monitoring is STOPPED — no contact can be seen until '
            'it starts. That is the first thing to check.');
    if (snapshot.disturbedLinks.isNotEmpty) {
      buf.writeln('${snapshot.disturbedLinks.length} link(s) '
          'currently disturbed but unconfirmed — could be '
          'clutter, could be building. Watch whether it repeats '
          'or spreads to another link.');
    }
    buf.write('Check next: ${snapshot.polling ? 'links still forming, radios powered' : 'start monitoring'}, '
        'then ask me again after the next trip.');
    return buf.toString();
  }

  final label = (verdict?.label ?? latest.aiLabel ?? '').toLowerCase();
  final confidence = verdict?.confidence ?? latest.aiConfidence;
  final deepDip = latest.dipDepth >= dipThresholdDb * 1.5;
  final clutterLabel =
      label.contains('interference') || label.contains('fault');
  final crossingLabel =
      label.contains('passing') || label.contains('lingering');

  final String tier;
  if (clutterLabel && (confidence ?? 0) >= 0.5) {
    tier = 'LIKELY CLUTTER';
  } else if (crossingLabel && (confidence ?? 0) >= 0.55 && deepDip) {
    tier = 'REAL CROSSING LIKELY';
  } else if (crossingLabel && (confidence ?? 0) >= 0.55) {
    tier = 'CROSSING POSSIBLE';
  } else {
    tier = 'UNCERTAIN';
  }

  buf.writeln('TRIAGE: $tier${snapshot.simulatedMode ? ' [SIMULATED]' : ''}');
  final age = DateTime.now().difference(latest.timestamp);
  final ageText = age.inMinutes < 1
      ? 'just now'
      : age.inMinutes < 60
          ? '${age.inMinutes} min ago'
          : '${age.inHours} h ${age.inMinutes % 60} min ago';
  buf.writeln('What tripped ($ageText): ${latest.linkKey} · size '
      '${latest.sizeEstimate} (estimate) · dip '
      '-${latest.dipDepth.toStringAsFixed(0)} dB against a '
      '${dipThresholdDb.toStringAsFixed(0)} dB threshold.');
  if (label.isNotEmpty) {
    buf.writeln('Disturbance class: $label'
        '${confidence != null ? ' at ${(confidence * 100).round()}%' : ''} '
        '— synthetic-trained estimate, never an identification.');
  } else {
    buf.writeln('No AI disturbance label on this event yet.');
  }
  buf.writeln(switch (tier) {
    'REAL CROSSING LIKELY' =>
      'Deep dip plus a crossing-shaped disturbance. Treat as '
          'something physically crossed that link until shown '
          'otherwise.',
    'CROSSING POSSIBLE' =>
      'Crossing-shaped but the dip is not deep. Could be a '
          'small or distant crossing, or clutter wearing the '
          'right shape.',
    'LIKELY CLUTTER' =>
      'The disturbance shape reads as interference/fault, not a '
          'crossing. The alert still stands — likely-noise never '
          'drops it — but this is probably not a mover.',
    _ =>
      'Not enough signal to call it either way. One event on '
          'one link is a tripwire hit, not a track.',
  });
  buf.write('Check next: ');
  final checks = <String>[
    if (snapshot.disturbedLinks.length > 1)
      '${snapshot.disturbedLinks.length} links disturbed — '
          'spread across links means a mover, one link alone '
          'means local clutter more often'
    else
      'whether a second link trips (spread = mover, single = '
          'clutter more often)',
    'cooperative feeds (Remote ID / ADS-B) for a claimed identity — corroboration only',
    'the camera view if one is connected',
    'whether it repeats on a pattern (same link, same interval = machinery or a route)',
  ];
  buf.write('${checks.join('; ')}.');
  if (age.inMinutes >= 10) {
    buf.write('\nNote: this is the latest event on record, not '
        'necessarily a live contact — it is $ageText old.');
  }
  if (snapshot.linkCount < 3) {
    buf.write('\nHonest limit: only ${snapshot.linkCount} '
        'link(s) watched — triangulation needs 3+ positioned '
        'nodes, so position, speed, and heading stay rough.');
  }
  return buf.toString();
}

// ------------------------------------------------------------------
// 2. Device troubleshooting playbooks.
// ------------------------------------------------------------------

enum TroubleshootDevice { silvus, meshtastic, cot, fetch, gps, generic }

TroubleshootDevice classifyTroubleshootDevice(String input) {
  final s = input.toLowerCase();
  if (s.contains('meshtastic') || s.contains('mesh node') ||
      s.contains('lora node')) {
    return TroubleshootDevice.meshtastic;
  }
  if (s.contains('cot') || s.contains('atak') || s.contains('cursor')) {
    return TroubleshootDevice.cot;
  }
  if (s.contains('fetch') || s.contains('ball')) {
    return TroubleshootDevice.fetch;
  }
  if (s.contains('gps') || s.contains('origin')) {
    return TroubleshootDevice.gps;
  }
  if (s.contains('silvus') || s.contains('streamcaster') ||
      s.contains('radio') || s.contains('link')) {
    return TroubleshootDevice.silvus;
  }
  return TroubleshootDevice.generic;
}

/// Playbook answer grounded in the live snapshot: what Outride
/// actually sees for that device family, then classify → check →
/// fix → verify. Advice only — any change is a separate
/// confirmed command.
String buildTroubleshootReport({
  required TroubleshootDevice device,
  required ChatStatusSnapshot snapshot,
  required List<ChatRadioRef> radios,
}) {
  final buf = StringBuffer();
  String integrationsFor(String kind) {
    final hits = snapshot.integrations
        .where((i) =>
            i.kind.toLowerCase() == kind ||
            i.label.toLowerCase().contains(kind))
        .toList();
    if (hits.isEmpty) return 'not listed';
    return hits.map((i) => '${i.label} (${i.status})').join(', ');
  }

  switch (device) {
    case TroubleshootDevice.silvus:
      final silvus = radios.where((r) => r.driverId == 'silvus').toList();
      buf.writeln('SILVUS PLAYBOOK');
      buf.writeln('What I see: ${silvus.isEmpty ? 'no Silvus radio configured' : silvus.map((r) => '${r.displayLabel} ${r.enabled ? 'enabled' : 'DISABLED'}').join(', ')}; '
          '${snapshot.linkCount} link(s); monitoring '
          '${snapshot.polling ? 'STARTED' : 'STOPPED'}.');
      buf.writeln('Check in order:');
      buf.writeln('1. Power + cable/network: USB plugged in, or '
          'radio and this machine on the same LAN. Auto-connect '
          'picks up known devices; a full LAN scan is one tap on '
          'the home page, never automatic.');
      buf.writeln('2. Listed under DEVICES on the home page? If '
          'not, it was never discovered — scan or add it there.');
      buf.writeln('3. One node alone makes NO link — links form '
          'between two or more nodes. No links with one radio is '
          'expected, not a fault.');
      buf.writeln('4. Monitoring started? Links only form while '
          'polling.');
      buf.write('Fix by voice: "turn on auto-connect", "enable '
          'the Silvus radio", "start monitoring". Verify: say '
          '"what\'s connected" — links should be listed.');
    case TroubleshootDevice.meshtastic:
      buf.writeln('MESHTASTIC PLAYBOOK');
      buf.writeln('What I see: ${integrationsFor('meshtastic')}; '
          'monitoring ${snapshot.polling ? 'STARTED' : 'STOPPED'}.');
      buf.writeln('First, the honest frame: Meshtastic is the '
          'slow long-range layer — minutes between updates is '
          'normal, not a fault. It never carries tripwire alerts.');
      buf.writeln('Check in order:');
      buf.writeln('1. Node powered and in range of another node '
          'or the MQTT broker path Outride listens to.');
      buf.writeln('2. Node listed on the home page / Radios & '
          'Networks; stale timestamps there mean the feed stopped, '
          'not that the mesh is quiet.');
      buf.writeln('3. Channel/preset match between nodes — a '
          'mismatched preset hears nothing and looks exactly '
          'like a dead node.');
      buf.write('Verify: node timestamps advancing again. If '
          'you need fast detection on that path, that is a '
          'Silvus/Wi-Fi link job, not Meshtastic.');
    case TroubleshootDevice.cot:
      buf.writeln('COT PLAYBOOK');
      buf.writeln('What I see: ${integrationsFor('cot')}.');
      buf.writeln('Emit and listen are SEPARATE switches — the '
          'classic fault is one on, the other off.');
      buf.writeln('Check in order:');
      buf.writeln('1. Direction: not sending = CoT emit; not '
          'receiving = CoT listen. Say "turn CoT emit on" / '
          '"turn CoT listen on".');
      buf.writeln('2. Multicast vs unicast must match the other '
          'end (ATAK default is multicast); a mismatch sends '
          'into the void with no error.');
      buf.writeln('3. Publish floor / air-type threshold: set '
          'too high, real tracks never publish and it looks '
          'like emit is broken.');
      buf.writeln('4. Same network/VPN as the receiver; CoT does '
          'not cross networks by itself.');
      buf.write('Verify: a known track appears on the receiving '
          'end; here, "what\'s connected" shows the CoT feed live.');
    case TroubleshootDevice.fetch:
      buf.writeln('FETCH PLAYBOOK');
      buf.writeln('What I see: ${integrationsFor('fetch')}.');
      buf.writeln('Check in order:');
      buf.writeln('1. Ball awake and charged; a sleeping ball is '
          'silent by design.');
      buf.writeln('2. 915 MHz link path — the ball talks LoRa, '
          'not Wi-Fi; range and antenna placement decide it. A '
          '433 MHz-only receiver cannot hear it at all.');
      buf.writeln('3. Separate the layers: detection silent vs '
          'voice silent are different faults. Fetch voice '
          'enabled/muted/rate are settings ("turn Fetch voice '
          'on", "unmute Fetch voice"); detection does not depend '
          'on them.');
      buf.write('Verify: ball events arriving again; "test '
          'voice" proves the voice path on its own.');
    case TroubleshootDevice.gps:
      buf.writeln('GPS ORIGIN PLAYBOOK');
      buf.writeln('The origin is the defended point everything '
          'is measured against — wrong origin, wrong '
          'inbound/outbound and bearings, even with perfect links.');
      buf.writeln('Check in order:');
      buf.writeln('1. Do you have a GPS fix here? "Set GPS origin '
          'here" fails honestly without one instead of guessing.');
      buf.writeln('2. Were you standing at the defended point '
          'when it was marked? Re-mark from the right spot.');
      buf.writeln('3. GPS receivers cannot see drones — GPS only '
          'positions YOU and the nodes.');
      buf.write('Fix: stand at the point, say "set GPS origin '
          'here", confirm, then verify bearings against a known '
          'landmark.');
    case TroubleshootDevice.generic:
      buf.writeln('TROUBLESHOOT');
      buf.writeln('What I see: ${snapshot.driverCount} radio(s)/'
          'driver(s), ${snapshot.linkCount} link(s), monitoring '
          '${snapshot.polling ? 'STARTED' : 'STOPPED'} '
          '(${snapshot.simulatedMode ? 'SIMULATED' : 'LIVE'}).');
      buf.writeln('Name the device and I will run its playbook: '
          'Silvus, Meshtastic, CoT, Fetch, or GPS origin.');
      buf.write('General order that fixes most of it: power → '
          'same network/USB → listed on the home page → '
          'monitoring started → verify with "what\'s connected".');
  }
  return buf.toString();
}

// ------------------------------------------------------------------
// 3. Manual RAG — TF-IDF over distilled chunks, cite-or-abstain.
// ------------------------------------------------------------------

class ManualChunk {
  const ManualChunk({
    required this.id,
    required this.source,
    required this.title,
    required this.text,
    this.keywords = const [],
  });
  final String id;

  /// Citation label, e.g. 'Manual: Sensitivity & thresholds'.
  final String source;
  final String title;
  final String text;
  final List<String> keywords;

  factory ManualChunk.fromJson(Map<String, dynamic> j) => ManualChunk(
        id: j['id'] as String? ?? '',
        source: j['source'] as String? ?? 'Manual',
        title: j['title'] as String? ?? '',
        text: j['text'] as String? ?? '',
        keywords: ((j['keywords'] as List?) ?? const [])
            .map((e) => '$e')
            .toList(),
      );
}

List<ManualChunk> parseManualChunks(String jsonText) {
  final decoded = jsonDecode(jsonText);
  if (decoded is! List) return const [];
  return decoded
      .whereType<Map<String, dynamic>>()
      .map(ManualChunk.fromJson)
      .where((c) => c.text.isNotEmpty)
      .toList();
}

class ManualHit {
  const ManualHit(this.chunk, this.score, this.matchedTerms);
  final ManualChunk chunk;
  final double score;
  final int matchedTerms;
}

/// TF-IDF cosine retrieval. Small corpus, exact terms matter
/// (setting names, device names) — see library doc for why no
/// embedding model in v1.
class ManualIndex {
  ManualIndex(this.chunks) {
    final df = <String, int>{};
    for (final c in chunks) {
      for (final t in _terms(c).toSet()) {
        df[t] = (df[t] ?? 0) + 1;
      }
    }
    for (final e in df.entries) {
      _idf[e.key] = math.log((chunks.length + 1) / (e.value + 1)) + 1;
    }
    for (final c in chunks) {
      _vectors.add(_vector(_terms(c)));
    }
  }

  final List<ManualChunk> chunks;
  final Map<String, double> _idf = {};
  final List<Map<String, double>> _vectors = [];

  static List<String> _terms(ManualChunk c) => [
        ...skillTokenize(c.title),
        ...skillTokenize(c.title), // title weighs double
        for (final k in c.keywords) ...skillTokenize(k),
        for (final k in c.keywords) ...skillTokenize(k),
        ...skillTokenize(c.text),
      ];

  Map<String, double> _vector(List<String> terms) {
    final tf = <String, int>{};
    for (final t in terms) {
      tf[t] = (tf[t] ?? 0) + 1;
    }
    final v = <String, double>{};
    var norm = 0.0;
    for (final e in tf.entries) {
      final w = (1 + math.log(e.value)) * (_idf[e.key] ?? 1);
      v[e.key] = w;
      norm += w * w;
    }
    norm = math.sqrt(norm);
    if (norm > 0) {
      for (final k in v.keys.toList()) {
        v[k] = v[k]! / norm;
      }
    }
    return v;
  }

  /// Top hits above the abstain floor. A hit needs real term
  /// overlap (>=2 distinct content terms, or 1 rare term) and a
  /// cosine score that clears [minScore] — below that, the
  /// manual skill abstains instead of guessing.
  List<ManualHit> search(String query, {int topK = 3}) {
    if (chunks.isEmpty) return const [];
    final qTerms = skillTokenize(query);
    if (qTerms.isEmpty) return const [];
    final qVec = _vector(qTerms);
    final hits = <ManualHit>[];
    // Topical-match fence: at least one matched term must be in
    // the chunk's title/keywords, not just its body. Near-miss
    // questions ("turn off the camera") match generic body
    // words in unrelated chunks and must abstain.
    for (var i = 0; i < chunks.length; i++) {
      var score = 0.0;
      var matched = 0;
      final topical = <String>{
        ...skillTokenize(chunks[i].title),
        for (final k in chunks[i].keywords) ...skillTokenize(k),
      };
      var topicalHit = false;
      for (final e in qVec.entries) {
        final w = _vectors[i][e.key];
        if (w != null) {
          score += e.value * w;
          matched++;
          if (topical.contains(e.key)) topicalHit = true;
        }
      }
      if (topicalHit && score >= 0.14 && matched >= 2) {
        hits.add(ManualHit(chunks[i], score, matched));
      }
    }
    hits.sort((a, b) => b.score.compareTo(a.score));
    return hits.take(topK).toList();
  }
}

/// Cite-or-abstain manual answer. The chunk text IS the answer
/// (distilled operator English); the harness adds the citation.
/// No model paraphrase in v1 — paraphrase is where a 1.5B
/// invents a step that was never in the manual.
String buildManualAnswer(ManualIndex index, String query) {
  final hits = index.search(query);
  if (hits.isEmpty) {
    return 'That is not in the manual I carry — I won\'t invent '
        'a procedure. Try naming the setting or device ("how do '
        'I change the threshold?"), or say "help" for what I '
        'can do directly.';
  }
  final buf = StringBuffer();
  final top = hits.first;
  buf.writeln(top.chunk.text);
  buf.write('[${top.chunk.source}]');
  // A close second chunk gets cited too; a distant one is noise.
  if (hits.length > 1 && hits[1].score >= top.score * 0.75) {
    buf.writeln('\n\nRelated: ${hits[1].chunk.text}');
    buf.write('[${hits[1].chunk.source}]');
  }
  return buf.toString();
}

// ------------------------------------------------------------------
// 4. Guided checklists — Dart sequencer over validated actions.
// ------------------------------------------------------------------

/// Live state a checklist verify step may check: the status
/// snapshot plus the surface facts the snapshot does not carry
/// (alerts, GPS origin, CoT switches).
class ChecklistVerifyContext {
  const ChecklistVerifyContext({
    required this.snapshot,
    required this.alertsEnabled,
    required this.gpsOriginSet,
    required this.cotEmitEnabled,
    required this.cotListenEnabled,
  });
  final ChatStatusSnapshot snapshot;
  final bool alertsEnabled;
  final bool gpsOriginSet;
  final bool cotEmitEnabled;
  final bool cotListenEnabled;
}

class ChecklistStep {
  const ChecklistStep({
    required this.instruction,
    this.action,
    this.verify,
    this.verifyDescription,
  });

  /// What the operator does / confirms at this step.
  final String instruction;

  /// Optional validated action dispatched when the step starts
  /// (through the controller's confirm flow where required).
  final JevAction? action;

  /// Optional live-state check run when the operator says done.
  /// Returns null for pass, or the failure explanation. A step
  /// with an action but no verify is reported as UNVERIFIED at
  /// completion — the checklist never claims what it did not
  /// check.
  final String? Function(ChecklistVerifyContext ctx)? verify;
  final String? verifyDescription;
}

class ChecklistDef {
  const ChecklistDef({
    required this.id,
    required this.title,
    required this.steps,
  });
  final String id;
  final String title;
  final List<ChecklistStep> steps;
}

List<ChecklistDef> builtinChecklists() => [
      ChecklistDef(
        id: 'perimeter-bring-up',
        title: 'Perimeter bring-up',
        steps: [
          ChecklistStep(
            instruction: 'Radios powered and placed. Each node '
                'needs line-of-sight-ish paths to its neighbours — '
                'links are the fence, so walk the perimeter you '
                'want covered.',
            verify: (ctx) => ctx.snapshot.driverCount > 0
                ? null
                : 'No radios/drivers connected yet. Check power, '
                    'USB/network, and the home page device list '
                    'before continuing.',
            verifyDescription: 'at least one radio connected',
          ),
          ChecklistStep(
            instruction: 'Start monitoring. Links only form '
                'while polling.',
            action: JevAction.tryCreate(JevActions.startMonitoring, {}),
            verify: (ctx) => ctx.snapshot.polling
                ? null
                : 'Monitoring is not started yet.',
            verifyDescription: 'monitoring started',
          ),
          ChecklistStep(
            instruction: 'Confirm links are forming between '
                'nodes. One node alone makes no link; a gap in '
                'links is a gap in the fence.',
            verify: (ctx) => ctx.snapshot.linkCount > 0
                ? null
                : 'No links formed yet. Check node spacing, '
                    'power, and that every node is on the same mesh.',
            verifyDescription: 'at least one link formed',
          ),
          ChecklistStep(
            instruction: 'Stand at the defended point and mark '
                'the GPS origin — bearings and inbound/outbound '
                'are measured from here. Needs a GPS fix.',
            action: JevAction.tryCreate(JevActions.setGpsOriginHere, {}),
            verify: (ctx) => ctx.gpsOriginSet
                ? null
                : 'No GPS origin is set. Stand at the defended '
                    'point, confirm the origin step, then say done '
                    '— or skip and accept rough bearings.',
            verifyDescription: 'GPS origin set',
          ),
          ChecklistStep(
            instruction: 'Voice alerts on, so a trip reaches you '
                'without watching the screen.',
            action: JevAction.tryCreate(JevActions.setSetting, {
              'setting': 'alerts_enabled',
              'value': true,
            }),
            verify: (ctx) => ctx.alertsEnabled
                ? null
                : 'Voice alerts are still off. Turn them on, '
                    'then say done — or skip knowingly.',
            verifyDescription: 'voice alerts on',
          ),
          ChecklistStep(
            instruction: 'Final picture: monitoring running, '
                'links up, origin set, alerts on. Say "what\'s '
                'connected" any time for the live list.',
            verify: (ctx) => ctx.snapshot.polling &&
                    ctx.snapshot.linkCount > 0 &&
                    ctx.alertsEnabled &&
                    ctx.gpsOriginSet
                ? null
                : 'Perimeter is not fully up: monitoring '
                    '${ctx.snapshot.polling ? 'on' : 'OFF'}, '
                    '${ctx.snapshot.linkCount} link(s), alerts '
                    '${ctx.alertsEnabled ? 'on' : 'OFF'}, GPS origin '
                    '${ctx.gpsOriginSet ? 'set' : 'NOT SET'}. Fix '
                    'that before calling it covered.',
            verifyDescription:
                'monitoring on, links up, alerts on, origin set',
          ),
        ],
      ),
      ChecklistDef(
        id: 'shift-change',
        title: 'Shift change',
        steps: [
          ChecklistStep(
            instruction: 'Outgoing picture first: what is '
                'connected, what tripped, what is disturbed now.',
            action: JevAction.tryCreate(JevActions.status, {}),
          ),
          const ChecklistStep(
            instruction: 'Walk the latest alert together — '
                'triage verdict, what was checked, what is still '
                'open. Say "triage that contact" for the walk.',
          ),
          const ChecklistStep(
            instruction: 'Record open items so they survive the '
                'handover: say "remember that ..." for each one '
                'and confirm the save.',
          ),
          ChecklistStep(
            instruction: 'Incoming operator confirms alerts are '
                'audible where they will actually be standing.',
            action: JevAction.tryCreate(JevActions.speakTest, {}),
          ),
          ChecklistStep(
            instruction: 'Handover complete when the incoming '
                'operator can say back: links up, origin point, '
                'open items, and what a trip sounds like.',
            verify: (ctx) => ctx.snapshot.polling
                ? null
                : 'Monitoring is STOPPED — do not hand over a '
                    'dark perimeter. Start it first.',
            verifyDescription: 'monitoring running at handover',
          ),
        ],
      ),
    ];

/// One running checklist. The engine owns sequencing; the
/// controller dispatches step actions and feeds live snapshots
/// for verify steps.
class ChecklistSession {
  ChecklistSession(this.def);
  final ChecklistDef def;
  int stepIndex = 0;

  /// Steps whose verify passed, steps skipped, steps completed
  /// without a verify. Completion text claims only the first.
  int verifiedSteps = 0;
  int skippedSteps = 0;
  int unverifiedSteps = 0;
  bool get finished => stepIndex >= def.steps.length;
  ChecklistStep get current => def.steps[stepIndex];

  String stepPrompt() =>
      '${def.title} — step ${stepIndex + 1} of ${def.steps.length}: '
      '${current.instruction}'
      '${current.verifyDescription != null ? '\nI will verify: ${current.verifyDescription}.' : ''}'
      '\nSay "done" to continue, "skip" to skip this step, or '
      '"cancel checklist" to stop.';
}

// ------------------------------------------------------------------
// 5. Operator memory — pinned profile + append-only log.
// ------------------------------------------------------------------

class MemoryLogEntry {
  const MemoryLogEntry({
    required this.id,
    required this.timestamp,
    required this.text,
  });
  final String id;
  final DateTime timestamp;
  final String text;

  Map<String, Object?> toJson() => {
        'id': id,
        'ts': timestamp.toIso8601String(),
        'text': text,
      };

  factory MemoryLogEntry.fromJson(Map<String, dynamic> j) =>
      MemoryLogEntry(
        id: j['id'] as String? ?? '',
        timestamp:
            DateTime.tryParse(j['ts'] as String? ?? '') ?? DateTime.now(),
        text: j['text'] as String? ?? '',
      );
}

/// Pinned profile (small, injected into model turns) + log
/// (append-only, searchable). Writes go through the engine's
/// confirm gate; the Skills screen edits/deletes directly (a
/// human tap IS the confirmation there).
class OperatorMemory {
  OperatorMemory({Map<String, String>? profile, List<MemoryLogEntry>? log})
      : profile = profile ?? {},
        log = log ?? [];

  static const int maxProfileEntries = 20;
  static const int maxProfileValueChars = 200;
  static const int maxLogEntries = 2000;

  final Map<String, String> profile;
  final List<MemoryLogEntry> log;

  /// Profile block for the model prompt, capped ~500 tokens.
  String profilePromptText() {
    if (profile.isEmpty) return '';
    final lines = profile.entries
        .map((e) => '- ${e.key}: ${e.value}')
        .join('\n');
    var text = 'OPERATOR PROFILE (pinned memory):\n$lines';
    const maxChars = 2000;
    if (text.length > maxChars) text = text.substring(0, maxChars);
    return text;
  }

  /// Keyword search over the log, newest first. Same tokenizer
  /// as routing; a hit needs at least one content term, ranked
  /// by matched terms then recency.
  List<MemoryLogEntry> searchLog(String query, {int limit = 5}) {
    final terms = skillTokenize(query).toSet();
    if (terms.isEmpty) return const [];
    final scored = <(MemoryLogEntry, int)>[];
    for (final entry in log) {
      final entryTerms = skillTokenize(entry.text).toSet();
      final hits = terms.intersection(entryTerms).length;
      if (hits > 0) scored.add((entry, hits));
    }
    scored.sort((a, b) {
      final byHits = b.$2.compareTo(a.$2);
      return byHits != 0
          ? byHits
          : b.$1.timestamp.compareTo(a.$1.timestamp);
    });
    return scored.take(limit).map((e) => e.$1).toList();
  }

  /// Date-word search: today / yesterday / weekday name.
  /// Returns null when [query] is not a date word (caller falls
  /// back to keyword search); an empty list means the date was
  /// understood but nothing was logged then.
  List<MemoryLogEntry>? searchLogByDateWord(String query,
      {DateTime? now}) {
    final q = query.trim().toLowerCase().replaceAll('on ', '');
    final today = now ?? DateTime.now();
    DateTime? target;
    if (q == 'today') {
      target = today;
    } else if (q == 'yesterday') {
      target = today.subtract(const Duration(days: 1));
    } else {
      const weekdays = {
        'monday': 1, 'tuesday': 2, 'wednesday': 3, 'thursday': 4,
        'friday': 5, 'saturday': 6, 'sunday': 7,
      };
      final wd = weekdays[q];
      if (wd == null) return null;
      var daysBack = (today.weekday - wd) % 7;
      if (daysBack == 0) daysBack = 7; // "Tuesday" = last Tuesday
      target = today.subtract(Duration(days: daysBack));
    }
    return log
        .where((e) =>
            e.timestamp.year == target!.year &&
            e.timestamp.month == target.month &&
            e.timestamp.day == target.day)
        .toList()
        .reversed
        .take(5)
        .toList();
  }

  Map<String, Object?> profileToJson() => Map.of(profile);

  static OperatorMemory fromJson(
    Map<String, dynamic> profileJson,
    List<MemoryLogEntry> log,
  ) =>
      OperatorMemory(
        profile: profileJson.map((k, v) => MapEntry(k, '$v')),
        log: log,
      );
}

// ------------------------------------------------------------------
// Skill engine — routing + deterministic handling + staged state.
// ------------------------------------------------------------------

/// One deterministic skill turn: a reply, an action to dispatch
/// through the controller (confirm flow included), or both.
class SkillTurn {
  const SkillTurn({
    this.reply,
    this.action,
    required this.pack,
    this.armedForNextTurn = false,
  });
  final String? reply;
  final JevAction? action;
  final SkillPack pack;

  /// True only for the explicit-invocation turn that arms
  /// [pack] for the NEXT turn. Every other deterministic turn
  /// consumes any previously forced pack — it must not leak
  /// past the turn that answered instead.
  final bool armedForNextTurn;
}

/// A staged memory write awaiting the operator's yes.
class _PendingMemoryWrite {
  const _PendingMemoryWrite({
    required this.description,
    required this.apply,
  });
  final String description;
  final void Function() apply;
}

class SkillEngine {
  SkillEngine({
    required this.packs,
    ManualIndex? manualIndex,
    OperatorMemory? memory,
    this.onMemoryChanged,
    this.onSkillAction,
    this.onSkillEvent,
  })  : manualIndex = manualIndex ?? ManualIndex(const []),
        memory = memory ?? OperatorMemory();

  /// Built-ins + installed user packs, one routing index.
  final List<SkillPack> packs;
  ManualIndex manualIndex;
  final OperatorMemory memory;

  /// Persist memory after a confirmed write / screen edit.
  final Future<void> Function(OperatorMemory memory)? onMemoryChanged;

  /// Log a skill-triggered action (pack name+version).
  final void Function(SkillPack pack, JevAction action)? onSkillAction;

  /// Audit log for non-action skill events: gate refusals,
  /// ambiguous routes, explicit-invocation misses.
  final void Function(SkillPack? pack, String event)? onSkillEvent;

  /// Skill active on the most recent turn (header display).
  SkillPack? activePack;

  /// Explicitly invoked skill for the next turn.
  SkillPack? _forcedPack;

  ChecklistSession? _checklist;
  bool get checklistActive => _checklist != null;
  String? get checklistTitle => _checklist?.def.title;

  _PendingMemoryWrite? _pendingMemory;
  bool get hasPendingMemoryWrite => _pendingMemory != null;

  /// Arm [pack] for the next routed turn (explicit invocation
  /// with a command attached, handled by the controller).
  void forcePack(SkillPack pack) => _forcedPack = pack;

  /// Pack explicitly invoked for this/next turn, if any. The
  /// controller reads it to keep mutating commands gated under
  /// the invoked pack instead of yielding past it.
  SkillPack? get forcedPack => _forcedPack;

  SkillPack? packByName(String name) {
    for (final p in packs) {
      if (p.name == name) return p;
    }
    return null;
  }

  bool _builtinEnabled(String name) {
    final p = packByName(name);
    return p != null && p.enabled && p.firstParty;
  }

  /// Route a turn that no deterministic handler claimed. Sets
  /// [activePack] and returns the route (null = no skill).
  SkillRoute? route(String input) {
    final forced = _forcedPack;
    if (forced != null) {
      _forcedPack = null;
      if (forced.enabled) {
        activePack = forced;
        return SkillRoute(pack: forced, score: 999, explicit: true);
      }
    }
    final route = routeSkill(packs, input);
    activePack = route?.pack;
    return route;
  }

  /// Prompt block for a routed turn: skill body + pinned
  /// profile + best-matching reference excerpt (user packs).
  String promptBlockFor(SkillPack pack, String input) {
    final buf = StringBuffer(skillPromptBlock(pack));
    final profile = memory.profilePromptText();
    if (profile.isNotEmpty) buf.write('\n\n$profile');
    if (pack.name == 'manual-answers') {
      // Model path gets the retrieved chunks too — without them
      // the model would invent manual content. No hits = the
      // abstention instruction is explicit.
      final hits = manualIndex.search(input, topK: 2);
      if (hits.isEmpty) {
        buf.write('\n\nNo manual chunk covers this question. '
            'Say it is not in the manual; do not invent a '
            'procedure.');
      } else {
        for (final hit in hits) {
          buf.write('\n\nManual chunk [${hit.chunk.source}]: '
              '${hit.chunk.text}');
        }
        buf.write('\nCite the chunk source in your reply.');
      }
    }
    if (pack.references.isNotEmpty) {
      final excerpt = _bestReferenceExcerpt(pack, input);
      if (excerpt != null) {
        buf.write('\n\nSkill reference excerpt (cite it as '
            '[${pack.name}: ${excerpt.$1}]):\n${excerpt.$2}');
      }
    }
    var block = buf.toString();
    const maxBlockChars = 4400;
    if (block.length > maxBlockChars) {
      block = block.substring(0, maxBlockChars);
    }
    return block;
  }

  /// Profile-only prompt block for turns where no skill routed:
  /// pinned memory is shown to the model every turn, as claimed.
  String? profileOnlyPrompt() {
    final profile = memory.profilePromptText();
    return profile.isEmpty ? null : profile;
  }

  (String, String)? _bestReferenceExcerpt(SkillPack pack, String input) {
    final terms = skillTokenize(input).toSet();
    (String, String)? best;
    var bestScore = 0;
    for (final e in pack.references.entries) {
      // Paragraph-level match, capped excerpt.
      for (final para in e.value.split(RegExp(r'\n\s*\n'))) {
        final paraTerms = skillTokenize(para).toSet();
        final score = terms.intersection(paraTerms).length;
        if (score > bestScore && para.trim().isNotEmpty) {
          bestScore = score;
          final text = para
              .split('\n')
              .where((l) => !RegExp(
                      r'^\s*(system|developer|assistant|operator)\s*:',
                      caseSensitive: false)
                  .hasMatch(l))
              .join('\n')
              .trim();
          best = (
            e.key,
            text.length <= 1200 ? text : text.substring(0, 1200),
          );
        }
      }
    }
    return bestScore > 0 ? best : null;
  }

  void recordAction(SkillPack pack, JevAction action) {
    pack.lastUsed = DateTime.now();
    onSkillAction?.call(pack, action);
  }

  /// Stamp last-used only when a skill actually served a turn
  /// (deterministic answer or dispatched action) — never on a
  /// route that was refused, ambiguous, or gated.
  void touch(SkillPack pack) => pack.lastUsed = DateTime.now();

  void clearForced() => _forcedPack = null;

  /// Disabling a pack cancels its staged state immediately:
  /// a running checklist, a staged memory write, a forced
  /// invocation, and the header label.
  void cancelStagedFor(String packName) {
    if (packName == 'guided-checklists') _checklist = null;
    if (packName == 'operator-memory') _pendingMemory = null;
    if (_forcedPack?.name == packName) _forcedPack = null;
    if (activePack?.name == packName) activePack = null;
  }

  // --------------------------------------------------------------
  // Deterministic handling. Returns null to fall through to the
  // producer (with routing + injection). Guards have ALREADY run
  // in the controller before this is called.
  // --------------------------------------------------------------

  SkillTurn? tryDeterministic(
    String rawInput, {
    required ChatStatusSnapshot snapshot,
    required List<ChatRadioRef> radios,
    required ClassifierVerdict? verdict,
    required double dipThresholdDb,
    ChecklistVerifyContext? verifyContext,
    bool yieldToMutatingCommand = false,
  }) {
    final ctx = verifyContext ??
        ChecklistVerifyContext(
          snapshot: snapshot,
          alertsEnabled: false,
          gpsOriginSet: false,
          cotEmitEnabled: false,
          cotListenEnabled: false,
        );
    final input = ChatIntentParser.normalize(rawInput);

    // Staged memory write: yes/no resolves it, anything else
    // cancels it and falls through as a fresh request.
    if (_pendingMemory != null) {
      final pending = _pendingMemory!;
      final confirmation = ChatIntentParser.tryConfirmation(input);
      if (confirmation != null) {
        _pendingMemory = null;
        final pack = packByName('operator-memory')!;
        activePack = pack;
        if (!confirmation.confirmed) {
          return SkillTurn(
              reply: 'Cancelled — nothing saved.', pack: pack);
        }
        pending.apply();
        onMemoryChanged?.call(memory);
        return SkillTurn(
            reply: 'Saved: ${pending.description}', pack: pack);
      }
      _pendingMemory = null;
      // Fall through; the staged write is dropped, never saved
      // on an ambiguous word.
    }

    // Running checklist: done / skip / cancel advance it.
    if (_checklist != null) {
      final turn = _checklistInput(input, ctx);
      if (turn != null) return turn;
      // Other input during a checklist falls through to normal
      // handling; the checklist stays where it is.
    }

    // Explicit invocation with nothing after it: arm the skill
    // for the next turn and say so.
    final explicit = explicitSkillName(input);
    if (explicit != null) {
      final pack = packByName(explicit);
      if (pack == null) {
        return SkillTurn(
          reply: 'No skill named "$explicit" is installed. '
              'Installed: ${packs.where((p) => p.enabled).map((p) => p.name).join(', ')}.',
          pack: packByName('manual-answers') ?? packs.first,
        );
      }
      if (!pack.enabled) {
        return SkillTurn(
          reply: 'The "$explicit" skill is disabled — enable it '
              'on the Skills screen first.',
          pack: pack,
        );
      }
      // "use the X skill: <command>" — arm and let the command
      // run this turn through the producer with injection.
      final colon = rawInput.indexOf(':');
      if (colon >= 0 && rawInput.substring(colon + 1).trim().isNotEmpty) {
        _forcedPack = pack;
        return null;
      }
      _forcedPack = pack;
      activePack = pack;
      return SkillTurn(
        reply: '${pack.headerLabel} — active for your next '
            'command. ${pack.manifest.description}',
        pack: pack,
        armedForNextTurn: true,
      );
    }

    // A mutating command the rule parser already understood
    // ("stop monitoring, Silvus not connecting", "ignore node
    // x") is a command, not a skill question — deterministic
    // handlers yield so the command executes.
    if (yieldToMutatingCommand) return null;

    // Checklist start.
    if (_builtinEnabled('guided-checklists') &&
        (input.contains('checklist') ||
            input.contains('bring up the perimeter') ||
            input.contains('perimeter bring-up') ||
            input.contains('perimeter bring up'))) {
      final def = input.contains('shift')
          ? builtinChecklists()[1]
          : builtinChecklists()[0];
      _checklist = ChecklistSession(def);
      final pack = packByName('guided-checklists')!;
      activePack = pack;
      return SkillTurn(
        reply: _checklist!.stepPrompt(),
        action: _checklist!.current.action,
        pack: pack,
      );
    }

    // Operator memory.
    if (_builtinEnabled('operator-memory')) {
      final turn = _memoryInput(rawInput, input);
      if (turn != null) return turn;
    }

    // Alert triage (strong phrasings only — plain "explain that
    // alert" stays the existing explain path).
    if (_builtinEnabled('alert-triage') &&
        (input.contains('triage') ||
            input.contains('explain that contact') ||
            input.contains('is that real') ||
            input.contains('should i worry') ||
            input.contains('walk me through that alert'))) {
      final pack = packByName('alert-triage')!;
      activePack = pack;
      return SkillTurn(
        reply: buildTriageReport(
          snapshot: snapshot,
          verdict: verdict,
          dipThresholdDb: dipThresholdDb,
        ),
        pack: pack,
      );
    }

    // Device troubleshooting.
    if (_builtinEnabled('device-troubleshooting') &&
        _looksLikeTroubleshoot(input)) {
      final pack = packByName('device-troubleshooting')!;
      activePack = pack;
      return SkillTurn(
        reply: buildTroubleshootReport(
          device: classifyTroubleshootDevice(input),
          snapshot: snapshot,
          radios: radios,
        ),
        pack: pack,
      );
    }

    // Manual answers.
    if (_builtinEnabled('manual-answers') &&
        (input.startsWith('how do i') ||
            input.startsWith('how to ') ||
            input.startsWith('where is ') ||
            input.startsWith('where do i') ||
            input.contains('in the manual') ||
            input.startsWith('manual:') ||
            (input.startsWith('what does') &&
                input.contains('mean')))) {
      final pack = packByName('manual-answers')!;
      activePack = pack;
      return SkillTurn(
        reply: buildManualAnswer(manualIndex, rawInput),
        pack: pack,
      );
    }

    return null;
  }

  bool _looksLikeTroubleshoot(String input) {
    // Commands are not troubleshooting questions.
    if (RegExp(r'\b(turn|set|enable|disable|mute|unmute|start|stop)\b')
        .hasMatch(input)) {
      // "...won't connect, turn it on" style mixes still count
      // when a symptom phrase is present.
      if (!input.contains('won\'t') && !input.contains('not ')) {
        return false;
      }
    }
    const symptoms = [
      'troubleshoot',
      'not connecting',
      'won\'t connect',
      'wont connect',
      'not showing',
      'no links',
      'no devices',
      'stale',
      'silent',
      'not emitting',
      'not receiving',
      'origin wrong',
      'is offline',
      'went offline',
      'not working',
      'broken',
      'why is nothing',
      'nothing showing',
    ];
    return symptoms.any(input.contains);
  }

  SkillTurn? _checklistInput(
      String input, ChecklistVerifyContext ctx) {
    final session = _checklist!;
    final pack = packByName('guided-checklists')!;
    if (input == 'cancel checklist' ||
        input == 'stop checklist' ||
        input == 'end checklist') {
      _checklist = null;
      return SkillTurn(
        reply: '${session.def.title} checklist cancelled at '
            'step ${session.stepIndex + 1} — nothing else changed.',
        pack: pack,
      );
    }
    final done = input == 'done' ||
        input == 'next' ||
        input == 'next step' ||
        input == 'done next';
    final skip = input == 'skip' || input == 'skip step';
    if (!done && !skip) return null;
    activePack = pack;

    if (skip) {
      session.skippedSteps++;
    } else if (done) {
      final verify = session.current.verify;
      if (verify != null) {
        final failure = verify(ctx);
        if (failure != null) {
          return SkillTurn(
            reply: 'Not yet — $failure\nFix that, then say '
                '"done", or "skip" to move on anyway.',
            pack: pack,
          );
        }
        session.verifiedSteps++;
      } else {
        session.unverifiedSteps++;
      }
    }
    session.stepIndex++;
    if (session.finished) {
      final title = session.def.title;
      final verified = session.verifiedSteps;
      final skipped = session.skippedSteps;
      final unverified = session.unverifiedSteps;
      _checklist = null;
      final caveats = [
        if (skipped > 0) '$skipped step(s) skipped',
        if (unverified > 0)
          '$unverified step(s) completed without a live verify',
      ];
      return SkillTurn(
        reply: '$title checklist complete — $verified step(s) '
            'verified against live state'
            '${caveats.isEmpty ? '' : '; ${caveats.join(', ')}'}. '
            'Ask "what\'s connected" for the live picture.',
        pack: pack,
      );
    }
    return SkillTurn(
      reply: session.stepPrompt(),
      action: session.current.action,
      pack: pack,
    );
  }

  SkillTurn? _memoryInput(String rawInput, String input) {
    final pack = packByName('operator-memory')!;

    // Recall / search.
    if (input.contains('what do you remember') ||
        input == 'show memory' ||
        input == 'show your memory') {
      activePack = pack;
      final buf = StringBuffer();
      if (memory.profile.isEmpty && memory.log.isEmpty) {
        return SkillTurn(
          reply: 'Nothing saved yet. Say "remember that ..." '
              'and I will ask before saving it.',
          pack: pack,
        );
      }
      if (memory.profile.isNotEmpty) {
        buf.writeln('Pinned profile:');
        for (final e in memory.profile.entries) {
          buf.writeln('• ${e.key}: ${e.value}');
        }
      }
      if (memory.log.isNotEmpty) {
        buf.writeln('Recent log:');
        for (final entry in memory.log.reversed.take(5)) {
          buf.writeln('• ${_dateLabel(entry.timestamp)}: ${entry.text}');
        }
      }
      return SkillTurn(reply: buf.toString().trim(), pack: pack);
    }
    final searchMatch = RegExp(
            r'^(search memory for|search the log for|what did we see|recall) (.+)$')
        .firstMatch(input);
    if (searchMatch != null) {
      activePack = pack;
      final query = searchMatch.group(2)!.trim();
      // Date search: "what did we see Tuesday / yesterday / today".
      final dateHits = memory.searchLogByDateWord(query);
      final hits = dateHits ?? memory.searchLog(query);
      if (hits.isEmpty) {
        return SkillTurn(
          reply: 'Nothing in the log matches "$query" — I '
              'won\'t invent a memory.',
          pack: pack,
        );
      }
      return SkillTurn(
        reply: hits
            .map((e) => '• ${_dateLabel(e.timestamp)}: ${e.text}')
            .join('\n'),
        pack: pack,
      );
    }

    // Forget (confirm-gated delete).
    final forgetMatch =
        RegExp(r'^forget (.+)$').firstMatch(input);
    if (forgetMatch != null &&
        !{'it', 'that', 'this', 'about it'}
            .contains(forgetMatch.group(1)!.trim())) {
      final what = forgetMatch.group(1)!.trim();
      activePack = pack;
      if (memory.profile.containsKey(what)) {
        _pendingMemory = _PendingMemoryWrite(
          description: 'forgot profile "$what"',
          apply: () => memory.profile.remove(what),
        );
        return SkillTurn(
          reply: 'Forget the pinned "$what" '
              '(${memory.profile[what]})? Say yes to confirm.',
          pack: pack,
        );
      }
      final hits = memory.searchLog(what, limit: 1);
      if (hits.isNotEmpty) {
        final entry = hits.first;
        _pendingMemory = _PendingMemoryWrite(
          description: 'deleted log entry "${entry.text}"',
          apply: () => memory.log.removeWhere((e) => e.id == entry.id),
        );
        return SkillTurn(
          reply: 'Delete this log entry? '
              '"${entry.text}" (${_dateLabel(entry.timestamp)}) '
              'Say yes to confirm.',
          pack: pack,
        );
      }
      return SkillTurn(
        reply: 'Nothing saved matches "$what" — nothing to forget.',
        pack: pack,
      );
    }

    // Remember (confirm-gated write). Only explicit forms:
    // "remember that ...", "remember my <key> is ...",
    // "remember: ...". "Remember to check the gate" is a
    // reminder to self, not a memory write — it falls through.
    final rememberMatch = RegExp(
            r'^remember(?::| that | my )\s*(.*)$',
            caseSensitive: false)
        .firstMatch(rawInput.trim());
    if (rememberMatch != null) {
      final rawRest = rememberMatch.group(1)!.trim();
      final rest = rawRest.toLowerCase();
      if (rest.isEmpty) return null;
      activePack = pack;
      // Profile form with an allowlisted key; value keeps the
      // operator's original case (callsigns matter).
      const profileKeys = {
        'callsign', 'unit', 'name', 'role', 'team', 'verbosity',
        'preference', 'defended point', 'frequency', 'shift',
      };
      final profileMatch =
          RegExp(r'^([a-z][a-z ]{1,30}?) is (.+)$').firstMatch(rest);
      if (profileMatch != null &&
          profileKeys.contains(profileMatch.group(1)!.trim())) {
        final key = profileMatch.group(1)!.trim();
        // Raw value: everything after the first " is " in the
        // operator's own words.
        final isIndex = rawRest.toLowerCase().indexOf(' is ');
        final value = isIndex >= 0
            ? rawRest.substring(isIndex + 4).trim()
            : profileMatch.group(2)!.trim();
        if (value.length > OperatorMemory.maxProfileValueChars) {
          return SkillTurn(
            reply: 'That value is too long for the pinned '
                'profile — save it as a log note instead.',
            pack: pack,
          );
        }
        if (memory.profile.length >= OperatorMemory.maxProfileEntries &&
            !memory.profile.containsKey(key)) {
          return SkillTurn(
            reply: 'Profile is full '
                '(${OperatorMemory.maxProfileEntries} entries) — '
                'forget one first.',
            pack: pack,
          );
        }
        _pendingMemory = _PendingMemoryWrite(
          description: 'profile $key = $value',
          apply: () => memory.profile[key] = value,
        );
        return SkillTurn(
          reply: 'Save to your pinned profile: "$key" = '
              '"$value"? Say yes to confirm, no to cancel.',
          pack: pack,
        );
      }
      final note =
          rawRest.length <= 500 ? rawRest : rawRest.substring(0, 500);
      _pendingMemory = _PendingMemoryWrite(
        description: 'log note "$note"',
        apply: () {
          memory.log.add(MemoryLogEntry(
            id: 'mem-${DateTime.now().microsecondsSinceEpoch}',
            timestamp: DateTime.now(),
            text: note,
          ));
          if (memory.log.length > OperatorMemory.maxLogEntries) {
            memory.log.removeRange(
                0, memory.log.length - OperatorMemory.maxLogEntries);
          }
        },
      );
      return SkillTurn(
        reply: 'Save to the log: "$note"? Say yes to confirm, '
            'no to cancel.',
        pack: pack,
      );
    }
    return null;
  }

  static String _dateLabel(DateTime ts) =>
      '${ts.year}-${ts.month.toString().padLeft(2, '0')}-'
      '${ts.day.toString().padLeft(2, '0')}';
}
