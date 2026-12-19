/// Universal plug-in detection (Jeremy, Dec 15 2026): anything
/// plugged in or appearing — camera, radio, LoRa/Meshtastic node,
/// Bluetooth/Wi-Fi sensor — gets identified, auto-connected when a
/// safe driver exists, and otherwise the operator gets a plain
/// reason + next step. Never a fake CONNECTED: a probe report is
/// CONNECTING or NEEDS A TAP until the real driver/feed proves it.
///
/// Safety: identification is passive (OS device list, name/class).
/// Radios are never transmitted to, never written to on serial
/// (opening a COM port can reset an ESP32; writing is transmit).
/// The only active probe remains each family's own validated
/// handshake (e.g. Silvus streamscape_data, receive-side API).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

enum PlugInKind { camera, radio, sensor, unknown }

enum PlugInOutcome {
  /// Identified; the real auto-connect path owns it now (UVC list,
  /// validated watcher). Status stays CONNECTING until proven.
  connecting,

  /// Identified but Outride cannot auto-connect it. [reason] and
  /// [nextStep] say why, in plain language.
  cannotConnect,
}

class PlugInReport {
  const PlugInReport({
    required this.id,
    required this.name,
    required this.kind,
    required this.outcome,
    required this.reason,
    required this.nextStep,
    required this.transport,
    this.familyId,
    this.port,
  });

  /// Stable dedupe id (USB instance id / family@address).
  final String id;
  final String name;
  final PlugInKind kind;
  final PlugInOutcome outcome;

  /// Plain-language why, e.g. "Can't connect: Windows reports a
  /// driver problem with this device."
  final String reason;

  /// What the operator can do, e.g. "Reinstall its driver, then
  /// replug it."
  final String nextStep;
  final String transport;
  final String? familyId;
  final String? port;

  String get bannerLine => outcome == PlugInOutcome.cannotConnect
      ? "CAN'T CONNECT TO ${name.toUpperCase()} — "
          '${reason.replaceFirst(RegExp(r"^Can't (auto-)?connect( yet)?: "), '')} $nextStep'
      : '${name.toUpperCase()} DETECTED — $reason';
}

/// Classify a plugged-in device from its OS name + device class.
/// A hypothesis for routing to a driver, never an identity claim.
({PlugInKind kind, String? familyId}) classifyPlugIn(
    String name, String deviceClass) {
  final n = name.toLowerCase();
  final c = deviceClass.toLowerCase();
  bool has(List<String> words) => words.any(n.contains);

  if (c == 'camera' ||
      c == 'image' ||
      has(['camera', 'webcam', 'oak', 'logitech c', 'uvc', 'video'])) {
    return (kind: PlugInKind.camera, familyId: 'camera');
  }
  if (has(['silvus', 'streamscape'])) {
    return (kind: PlugInKind.radio, familyId: 'silvus');
  }
  if (has(['meshtastic', 'heltec', 'lora', 'lr20', 'sx126', 'rak4631',
      't-beam', 'tbeam'])) {
    return (kind: PlugInKind.radio, familyId: 'meshtastic');
  }
  if (has(['doodle', 'mesh rider', 'mpu5', 'persistent systems'])) {
    return (kind: PlugInKind.radio, familyId: 'mpu5');
  }
  if (has(['esp32', 'cp210', 'ch340', 'ch910', 'ftdi', 'usb serial',
      'usb-serial', 'silicon labs', 'wch'])) {
    // A serial bridge: could be a Fetch/LR20/Heltec/ESP32 sensor.
    // Unknown which until it speaks — say so, never guess-connect.
    return (kind: PlugInKind.sensor, familyId: null);
  }
  if (c == 'ports' || c == 'net' || has(['radio', 'modem'])) {
    return (kind: PlugInKind.radio, familyId: null);
  }
  if (has(['bluetooth', 'ble'])) {
    return (kind: PlugInKind.sensor, familyId: 'ble');
  }
  return (kind: PlugInKind.unknown, familyId: null);
}

/// Map a raw connect/probe error to a plain cause + next step.
/// Used by every auto-connect path so the operator never sees a
/// bare exception or a silent failure.
({String cause, String nextStep}) plainConnectFailure(Object error) {
  final e = error.toString().toLowerCase();
  if (e.contains('timed out') || e.contains('timeout')) {
    return (
      cause: 'it did not answer in time',
      nextStep: 'Check it has power and is on the same network, then replug it.',
    );
  }
  if (e.contains('refused')) {
    return (
      cause: 'it refused the connection — its service may be off or on another port',
      nextStep: 'Check the device is powered and its network service is enabled.',
    );
  }
  if (e.contains('permission') || e.contains('access is denied') ||
      e.contains('unauthorized') || e.contains('401') || e.contains('403')) {
    return (
      cause: 'access was denied — it needs permission or credentials',
      nextStep: 'Allow access on the device, or add it manually with its login.',
    );
  }
  if (e.contains('in use') || e.contains('busy') || e.contains('sharing')) {
    return (
      cause: 'another app is already using it',
      nextStep: 'Close the other app (camera/serial tools), then replug it.',
    );
  }
  if (e.contains('driver') || e.contains('code 10') || e.contains('code 28') ||
      e.contains('unknown device')) {
    return (
      cause: 'Windows reports a driver problem with this device',
      nextStep: 'Install/reinstall its driver, then replug it.',
    );
  }
  if (e.contains('handshake') || e.contains('not a ') ||
      e.contains('unexpected response') || e.contains('invalid')) {
    return (
      cause: 'it answered, but not like the device Outride expected',
      nextStep: 'It may be a different model/firmware — add it manually if you know its type.',
    );
  }
  if (e.contains('unreachable') || e.contains('no route') ||
      e.contains('not found') || e.contains('no such')) {
    return (
      cause: 'it is not reachable at that address',
      nextStep: 'Check the cable/Wi-Fi and that it is on this network.',
    );
  }
  return (
    cause: 'the connection attempt failed (${error.toString().length > 80 ? '${error.toString().substring(0, 77)}…' : error})',
    nextStep: 'Replug it; if it keeps failing, add it manually from Radios & Networks.',
  );
}

/// Build the report for a newly appeared USB device.
PlugInReport reportForUsbDevice({
  required String instanceId,
  required String name,
  required String deviceClass,
  required String status,
  String? comPort,
}) {
  final cls = classifyPlugIn(name, deviceClass);
  final port = comPort ?? 'USB';
  if (status.toLowerCase() != 'ok') {
    final f = plainConnectFailure('driver problem: $status');
    return PlugInReport(
      id: instanceId,
      name: name,
      kind: cls.kind,
      outcome: PlugInOutcome.cannotConnect,
      reason: "Can't connect: ${f.cause}.",
      nextStep: f.nextStep,
      transport: 'USB',
      familyId: cls.familyId,
      port: port,
    );
  }
  return switch (cls.kind) {
    PlugInKind.camera => PlugInReport(
        id: instanceId,
        name: name,
        kind: cls.kind,
        outcome: PlugInOutcome.connecting,
        reason:
            'Camera auto-connect is adding it to the camera list (deactivated until you ACTIVATE it).',
        nextStep: 'Open Sensors → Camera and ACTIVATE it to deploy its tile.',
        transport: 'USB',
        familyId: cls.familyId,
        port: port,
      ),
    PlugInKind.radio when cls.familyId == 'silvus' => PlugInReport(
        id: instanceId,
        name: name,
        kind: cls.kind,
        outcome: PlugInOutcome.connecting,
        reason: 'Silvus detected — validating with its handshake.',
        nextStep: 'If validation fails, Outride will say why here.',
        transport: 'USB',
        familyId: cls.familyId,
        port: port,
      ),
    PlugInKind.radio when cls.familyId == 'meshtastic' => PlugInReport(
        id: instanceId,
        name: name,
        kind: cls.kind,
        outcome: PlugInOutcome.cannotConnect,
        reason:
            "Can't auto-connect: Meshtastic nodes join over Wi-Fi/TCP, not USB serial (Outride never writes to a radio's serial port).",
        nextStep:
            'Put the node on this Wi-Fi, then add it in Radios & Networks (Meshtastic, TCP 4403) — or leave it meshing and Outride hears it through a connected node.',
        transport: 'USB',
        familyId: cls.familyId,
        port: port,
      ),
    PlugInKind.radio => PlugInReport(
        id: instanceId,
        name: name,
        kind: cls.kind,
        outcome: PlugInOutcome.cannotConnect,
        reason:
            "Can't auto-connect: no validated auto-driver for this radio yet, and Outride will not transmit to probe it.",
        nextStep: 'Add it manually in Radios & Networks if its driver is listed.',
        transport: 'USB',
        familyId: cls.familyId,
        port: port,
      ),
    PlugInKind.sensor => PlugInReport(
        id: instanceId,
        name: name,
        kind: cls.kind,
        outcome: PlugInOutcome.cannotConnect,
        reason:
            "Can't auto-connect yet: this looks like a USB-serial sensor/board, and Outride can't tell which kind until it speaks (it never writes to serial to ask).",
        nextStep:
            'If it is a Fetch/LR20 bridge, it connects when its traffic is heard. If it is a Meshtastic/Heltec node, put it on this Wi-Fi and add it as Meshtastic (TCP 4403). Otherwise add it manually in Radios & Networks.',
        transport: 'USB',
        familyId: cls.familyId,
        port: port,
      ),
    PlugInKind.unknown => PlugInReport(
        id: instanceId,
        name: name,
        kind: cls.kind,
        outcome: PlugInOutcome.cannotConnect,
        reason: "Can't connect: Outride doesn't recognise this device type.",
        nextStep: 'If it is a camera or radio, add it manually; tell Roscoe what it is so it can be recognised next time.',
        transport: 'USB',
        familyId: null,
        port: port,
      ),
  };
}

/// One row of the OS USB device list.
class UsbDeviceRow {
  const UsbDeviceRow({
    required this.instanceId,
    required this.name,
    required this.deviceClass,
    required this.status,
    this.comPort,
  });
  final String instanceId;
  final String name;
  final String deviceClass;
  final String status;
  final String? comPort;
}

/// Watches the OS USB device list for appearances (Windows:
/// Get-PnpDevice, present-only, camera/ports/net/media classes).
/// First poll is a silent baseline — gear already plugged in at
/// launch is owned by the existing auto-connect paths; this
/// watcher reports what gets plugged in AFTER, plus any device
/// Windows flags with a driver problem. Read-only: it never opens
/// a device, never writes to serial, never transmits.
class UsbPlugInWatcher {
  UsbPlugInWatcher({
    required this.onReport,
    this.onRemoved,
    Future<List<UsbDeviceRow>> Function()? listDevices,
    this.pollInterval = const Duration(seconds: 8),
  }) : _list = listDevices ?? _defaultList;

  final void Function(PlugInReport report) onReport;

  /// Instance ids that disappeared (unplugged): rows/banners for
  /// them are stale and must clear.
  final void Function(List<String> instanceIds)? onRemoved;
  final Duration pollInterval;
  final Future<List<UsbDeviceRow>> Function() _list;

  Timer? _timer;
  Set<String>? _seen;
  final Set<String> _reportedProblems = {};
  bool _polling = false;

  void start() {
    stop();
    _timer = Timer.periodic(pollInterval, (_) => unawaited(pollOnce()));
    unawaited(pollOnce());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// One poll; public for tests. Never throws.
  Future<void> pollOnce() async {
    if (_polling) return;
    _polling = true;
    try {
      final allRows = await _list();
      // Noise filter: generic Net adapters (VPN/TAP/Hyper-V/Wi-Fi,
      // Silvus RNDIS) are owned by their family watchers — a
      // generic "can't connect this radio" banner for a VPN would
      // be wrong. Media endpoints that are not cameras (headsets)
      // and healthy unknown USB/Bluetooth nodes likewise stay
      // silent; driver-problem devices always report.
      final rows = allRows.where((r) {
        if (r.status.toLowerCase() != 'ok') return true;
        final cls = classifyPlugIn(r.name, r.deviceClass);
        final c = r.deviceClass.toLowerCase();
        if (c == 'net') return cls.familyId != null;
        if (c == 'media') return cls.kind == PlugInKind.camera;
        if (c == 'usb' || c == 'bluetooth') {
          return cls.kind != PlugInKind.unknown;
        }
        return true;
      }).toList();
      final ids = rows.map((r) => r.instanceId).toSet();
      if (_seen != null) {
        final gone = _seen!.difference(ids).toList();
        if (gone.isNotEmpty) onRemoved?.call(gone);
      }
      final baseline = _seen == null;
      for (final r in rows) {
        final isNew = !baseline && !_seen!.contains(r.instanceId);
        final problem = r.status.toLowerCase() != 'ok';
        if (isNew || (problem && !_reportedProblems.contains(r.instanceId))) {
          if (problem) _reportedProblems.add(r.instanceId);
          onReport(reportForUsbDevice(
            instanceId: r.instanceId,
            name: r.name,
            deviceClass: r.deviceClass,
            status: r.status,
            comPort: r.comPort,
          ));
        }
      }
      // A device that left can be reported again when replugged.
      _reportedProblems.removeWhere((id) => !ids.contains(id));
      _seen = ids;
    } catch (_) {
      // Enumeration failure is not a device failure; stay silent
      // rather than banner a guess. Next poll retries.
    } finally {
      _polling = false;
    }
  }

  static Future<List<UsbDeviceRow>> _defaultList() async {
    if (!Platform.isWindows) return const [];
    const script = r'''
Get-PnpDevice -PresentOnly -Class Camera,Image,Ports,Net,Media,Bluetooth,USB | ForEach-Object {
  $com = ''
  if ($_.FriendlyName -match '\((COM\d+)\)') { $com = $Matches[1] }
  [pscustomobject]@{ id=$_.InstanceId; name=$_.FriendlyName; class=$_.Class; status=[string]$_.Status; com=$com }
} | ConvertTo-Json -Compress
''';
    final proc = await Process.start(
      'powershell',
      ['-NoProfile', '-NonInteractive', '-Command', script],
    );
    final outFuture = proc.stdout.transform(utf8.decoder).join();
    final errFuture = proc.stderr.transform(utf8.decoder).join();
    int code;
    try {
      code = await proc.exitCode.timeout(const Duration(seconds: 20));
    } on TimeoutException {
      proc.kill();
      throw StateError('USB enumeration timed out');
    }
    await errFuture;
    if (code != 0) {
      // Throw, never []: an empty list would read as "everything
      // unplugged" and the next good poll would banner every
      // pre-existing device as newly plugged in.
      throw StateError('USB enumeration failed (exit $code)');
    }
    final res = (stdout: await outFuture);
    final out = res.stdout.trim();
    if (out.isEmpty) return const [];
    final decoded = jsonDecode(out);
    final list = decoded is List ? decoded : [decoded];
    return [
      for (final m in list.whereType<Map>())
        if ((m['name'] as String?)?.isNotEmpty ?? false)
          UsbDeviceRow(
            instanceId: '${m['id']}',
            name: '${m['name']}',
            deviceClass: '${m['class']}',
            status: '${m['status']}',
            comPort: (m['com'] as String?)?.isNotEmpty == true
                ? m['com'] as String
                : null,
          ),
    ];
  }
}
