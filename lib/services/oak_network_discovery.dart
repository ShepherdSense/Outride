/// Network OAK discovery (Dec 14 2026, Jeremy): his OAK4-D is
/// on Ethernet/PoE, not USB — UVC discovery can never see it.
/// Luxonis `oakctl device list --format json` is the vendor
/// discovery path (agent port 9998); this service runs it on
/// Windows, parses devices, and the camera hub polls it so a
/// network OAK auto-appears as a tile beside USB cameras.
///
/// Honest scope: discovery + status only. An OAK4 serves no
/// RTSP/HTTP stream until an OAK App is deployed to it
/// (tools/oak4_stream/ in this repo); the tile says so plainly
/// instead of pretending a feed exists.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

class OakNetworkDevice {
  const OakNetworkDevice({
    required this.serial,
    required this.model,
    required this.ip,
    this.os,
    this.agentVersion,
  });
  final String serial;
  final String model;
  final String ip;
  final String? os;
  final String? agentVersion;
  String get feedId => 'oak-net:$serial';
  String get label => '$model · $ip';
}

/// Parse `oakctl device list --format json` output. Pure seam.
List<OakNetworkDevice> parseOakctlDeviceList(String body) {
  try {
    final d = jsonDecode(body.trim());
    if (d is! Map<String, dynamic>) return const [];
    final items = d['items'];
    if (items is! List) return const [];
    final out = <OakNetworkDevice>[];
    for (final it in items) {
      if (it is! Map<String, dynamic>) continue;
      final ips = it['ip_addresses'];
      final rawIp = ips is List && ips.isNotEmpty ? ips.first : null;
      final ip = rawIp is String ? rawIp.trim() : '';
      if (ip.isEmpty || ip == 'null') continue; // USB-only / bad entry
      out.add(OakNetworkDevice(
        serial: '${it['serial_number'] ?? ip}',
        model: '${it['model'] ?? 'OAK'}',
        ip: ip,
        os: it['os']?.toString(),
        agentVersion: it['agent_version']?.toString(),
      ));
    }
    final seen = <String>{};
    return out.where((d) => seen.add(d.feedId)).toList();
  } catch (_) {
    return const [];
  }
}

/// Identify an OAK stream app from its /status JSON. Pure seam.
/// Self-heal: after a reset the OAK4-D changed IP and oakctl
/// listed nothing, yet its stream answered — subnet probe finds
/// it with no manual IP entry.
OakNetworkDevice? parseOakStreamStatus(String ip, String body) {
  try {
    final j = jsonDecode(body);
    if (j is! Map<String, dynamic>) return null;
    final looksOak = j.containsKey('fps') &&
        (j.containsKey('detections') || j.containsKey('depth') ||
         j.containsKey('frame_age_s') || j.containsKey('device'));
    if (!looksOak) return null;
    return OakNetworkDevice(
        serial: '${j['serial'] ?? j['device'] ?? ip}',
        model: '${j['model'] ?? 'OAK (Ethernet)'}', ip: ip);
  } catch (_) { return null; }
}

/// /24 host list for a local IPv4 address. Pure seam.
List<String> subnetHosts(String localIp) {
  final parts = localIp.split('.');
  if (parts.length != 4) return const [];
  return [for (var i = 1; i < 255; i++) '${parts[0]}.${parts[1]}.${parts[2]}.$i'];
}

Future<List<OakNetworkDevice>> probeOakSubnets() async {
  final found = <OakNetworkDevice>[];
  try {
    final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    final hosts = <String>{};
    for (final ni in ifs) {
      for (final a in ni.addresses) { hosts.addAll(subnetHosts(a.address)); }
    }
    final list = hosts.toList();
    for (var i = 0; i < list.length; i += 32) {
      final batch = list.skip(i).take(32);
      final results = await Future.wait(batch.map((ip) async {
        final c = HttpClient()..connectionTimeout = const Duration(milliseconds: 350);
        try {
          final req = await c.getUrl(Uri.parse('http://$ip:8080/status'));
          final resp = await req.close().timeout(const Duration(milliseconds: 600));
          if (resp.statusCode != 200) { await resp.drain<void>(); return null; }
          final body = await resp.transform(utf8.decoder).join()
              .timeout(const Duration(milliseconds: 600));
          return parseOakStreamStatus(ip, body);
        } catch (_) { return null; } finally { c.close(force: true); }
      }));
      found.addAll(results.whereType<OakNetworkDevice>());
      if (found.isNotEmpty) break;
    }
  } catch (_) {}
  return found;
}

class OakNetworkDiscovery {
  OakNetworkDiscovery({this.onChanged, Future<String?> Function()? runner,
      Future<List<OakNetworkDevice>> Function()? prober})
      : _runner = runner ?? _runOakctl,
        _prober = prober ?? probeOakSubnets;

  final void Function()? onChanged;
  final Future<String?> Function() _runner;
  final Future<List<OakNetworkDevice>> Function() _prober;
  DateTime? _lastProbe;
  List<OakNetworkDevice> devices = const [];
  String statusLine = 'OAK network discovery starting…';
  Timer? _timer;
  bool _busy = false;
  bool _stopped = false;

  static const _candidates = [
    r'C:\Program Files\oakctl\bin\oakctl.exe',
    r'C:\Program Files (x86)\oakctl\bin\oakctl.exe',
  ];

  static Future<String?> _runOakctl() async {
    if (!Platform.isWindows) return null;
    for (final exe in _candidates) {
      try {
        final proc = await Process.start(
            exe, ['device', 'list', '--format', 'json']);
        final outFuture = proc.stdout.transform(utf8.decoder).join();
        final code = await proc.exitCode
            .timeout(const Duration(seconds: 20), onTimeout: () {
          proc.kill();
          return -1;
        });
        if (code == 0) return await outFuture;
        if (code != -1) return null; // found binary, nonzero: stop
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  void start() {
    if (_timer != null) return;
    _stopped = false;
    unawaited(pollOnce());
    _timer = Timer.periodic(
        const Duration(seconds: 15), (_) => unawaited(pollOnce()));
  }

  Future<void> pollOnce() async {
    if (_busy) return;
    _busy = true;
    try {
      final body = await _runner();
      var found = body == null
          ? const <OakNetworkDevice>[]
          : parseOakctlDeviceList(body);
      if (found.isEmpty &&
          (_lastProbe == null ||
              DateTime.now().difference(_lastProbe!) >
                  const Duration(seconds: 45))) {
        _lastProbe = DateTime.now();
        found = await _prober(); // self-heal IP changes / oakctl miss
      }
      if (found.isEmpty && body == null) {
        statusLine = 'OAK network discovery unavailable — '
            'install oakctl (Luxonis) and plug the OAK into Ethernet.';
        devices = const [];
      } else {
        devices = found;
        statusLine = devices.isEmpty
            ? 'No network OAK found — check Ethernet/PoE link.'
            : devices.map((d) => '${d.label} connected (Ethernet)').join(' ');
      }
      if (!_stopped) onChanged?.call();
    } catch (_) {
      // runner failure: status stays, never unhandled
    } finally {
      _busy = false;
    }
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }
}
