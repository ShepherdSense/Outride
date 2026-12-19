/// PiCam network auto-discovery (Dec 15 2026, Jeremy): a
/// Raspberry Pi camera on the LAN auto-appears as a universal
/// camera tile — no IP typing, no manual picking.
///
/// Two lanes, both verified before a tile exists (a tile is
/// only created for an endpoint that actually answered as
/// video):
///  1. mDNS: query `_rtsp._tcp.local` + `_http._tcp.local`
///     on 224.0.0.251:5353, collect SRV/A candidates.
///  2. Subnet probe: every host in each local IPv4 /24
///     (private + link-local, max 4 subnets) is probed for
///     RTSP on 8554 (MediaMTX default) and MJPEG on 8080,
///     common paths only, bounded concurrency, short
///     timeouts, GET/DESCRIBE only — receive-only, nothing
///     is ever sent to a camera beyond a stream request.
///
/// Honest scope: discovery proves an endpoint answered as
/// RTSP-SDP or MJPEG at probe time. It does not prove the
/// camera is a Pi (any LAN camera answering those paths
/// tiles the same way, labeled by address), and fps shown
/// on the tile is measured at playback, never assumed here.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum PiCamKind { rtsp, mjpeg }

class PiCamDevice {
  const PiCamDevice({
    required this.ip,
    required this.kind,
    required this.url,
    this.name,
  });

  final String ip;
  final PiCamKind kind;

  /// Verified stream URL (rtsp://…:8554/cam or http://…:8080/stream).
  final String url;

  /// mDNS instance/host name when known, else null.
  final String? name;

  String get feedId => 'picam:$ip';
  String get label =>
      '${name ?? 'LAN camera'} · $ip · ${kind == PiCamKind.rtsp ? 'RTSP' : 'MJPEG'}';

  @override
  bool operator ==(Object other) =>
      other is PiCamDevice && other.ip == ip && other.url == url;
  @override
  int get hashCode => Object.hash(ip, url);
}

/// RTSP paths tried on 8554, in order. `/cam` is the path the
/// Pi-side MediaMTX setup in docs/picam-setup.md publishes.
const picamRtspPaths = ['/cam', '/stream', '/live', '/picam', '/video', '/'];

/// MJPEG paths tried on 8080 (rpicam MJPEG servers,
/// mjpg-streamer, MediaMTX-adjacent HTTP servers).
const picamMjpegPaths = [
  '/stream',
  '/stream.mjpg',
  '/mjpeg',
  '/video',
  '/cam.mjpg',
  '/?action=stream',
];

/// True when an RTSP response head is a 200 carrying SDP with
/// a video media line. Pure seam.
bool isRtspVideoResponse(String head) {
  if (!head.startsWith('RTSP/')) return false;
  final firstLine = head.split('\r\n').first;
  if (!RegExp(r' 200( |$)').hasMatch(firstLine)) return false;
  return head.contains('m=video'); // SDP audio-only must not tile
}

/// True when an HTTP response head is a 200 MJPEG stream.
/// Pure seam.
bool isMjpegResponse(String head) {
  if (!head.startsWith('HTTP/')) return false;
  final firstLine = head.split('\r\n').first;
  if (!RegExp(r' 200( |$)').hasMatch(firstLine)) return false;
  final lower = head.toLowerCase();
  // Multipart only: a single image/jpeg snapshot endpoint
  // is not a stream and must not tile as live video.
  return lower.contains('multipart/x-mixed-replace');
}

/// Hosts to probe for one local IPv4 address: its /24 minus
/// network/broadcast/self. Non-private, non-link-local and
/// loopback addresses yield nothing (never probe the public
/// internet or ourselves). Pure seam.
List<String> subnetProbeHosts(String localIp) {
  final parts = localIp.split('.').map(int.tryParse).toList();
  if (parts.length != 4 || parts.any((p) => p == null)) return const [];
  final a = parts[0]!, b = parts[1]!;
  final isPrivate =
      a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
  final isLinkLocal = a == 169 && b == 254;
  if (!isPrivate && !isLinkLocal) return const [];
  final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
  return [
    for (var h = 1; h <= 254; h++)
      if ('$prefix.$h' != localIp) '$prefix.$h',
  ];
}

/// Parse mpv's `estimated-vf-fps` property into a measured
/// fps, or null when unavailable/zero (tile then shows no
/// fps rather than inventing one). Pure seam.
double? parseMpvFps(String? raw) {
  final v = double.tryParse((raw ?? '').trim());
  if (v == null || v <= 0 || v > 240) return null;
  return v;
}

// ---------------------------------------------------------------------------
// mDNS (minimal DNS wire format; query + PTR/SRV/A parse)
// ---------------------------------------------------------------------------

Uint8List buildMdnsQuery(String service) {
  final out = BytesBuilder();
  out.add([0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]); // id, flags, qd=1
  for (final label in service.split('.')) {
    if (label.isEmpty) continue;
    out.addByte(label.length);
    out.add(ascii.encode(label));
  }
  out.addByte(0);
  out.add([0, 12, 0x80, 1]); // PTR, IN + QU bit: unicast reply
  return out.toBytes();
}

class MdnsCandidate {
  const MdnsCandidate({required this.host, required this.port, this.name});
  final String host; // IPv4 literal when an A record was present
  final int port;
  final String? name;
}

String? _readDnsName(Uint8List buf, int offset, [int depth = 0]) {
  if (depth > 8) return null;
  final labels = <String>[];
  var i = offset;
  while (i < buf.length) {
    final len = buf[i];
    if (len == 0) break;
    if (len & 0xC0 == 0xC0) {
      if (i + 1 >= buf.length) return null;
      final ptr = ((len & 0x3F) << 8) | buf[i + 1];
      final rest = _readDnsName(buf, ptr, depth + 1);
      if (rest == null) return null;
      if (rest.isNotEmpty) labels.add(rest);
      break;
    }
    if (i + 1 + len > buf.length) return null;
    labels
        .add(ascii.decode(buf.sublist(i + 1, i + 1 + len), allowInvalid: true));
    i += 1 + len;
  }
  return labels.join('.');
}

int _skipDnsName(Uint8List buf, int offset) {
  var i = offset;
  while (i < buf.length) {
    final len = buf[i];
    if (len == 0) return i + 1;
    if (len & 0xC0 == 0xC0) return i + 2;
    i += 1 + len;
  }
  return i;
}

/// Parse one mDNS response packet into SRV+A candidates.
/// Malformed packets yield nothing, never throw. Pure seam.
List<MdnsCandidate> parseMdnsResponse(Uint8List buf) {
  try {
    if (buf.length < 12) return const [];
    int u16(int o) => (buf[o] << 8) | buf[o + 1];
    final qd = u16(4), an = u16(6), ns = u16(8), ar = u16(10);
    var i = 12;
    for (var q = 0; q < qd; q++) {
      i = _skipDnsName(buf, i) + 4;
    }
    final aRecords = <String, String>{}; // hostname -> ipv4
    final srv = <({String instance, String target, int port})>[];
    for (var r = 0; r < an + ns + ar; r++) {
      if (i >= buf.length) break;
      final name = _readDnsName(buf, i) ?? '';
      i = _skipDnsName(buf, i);
      if (i + 10 > buf.length) break;
      final type = u16(i);
      final rdLen = u16(i + 8);
      final rd = i + 10;
      if (rd + rdLen > buf.length) break;
      if (type == 1 && rdLen == 4) {
        aRecords[name.toLowerCase()] =
            '${buf[rd]}.${buf[rd + 1]}.${buf[rd + 2]}.${buf[rd + 3]}';
      } else if (type == 33 && rdLen >= 7) {
        final port = u16(rd + 4);
        final target = _readDnsName(buf, rd + 6) ?? '';
        if (target.isNotEmpty && port > 0) {
          srv.add((instance: name, target: target, port: port));
        }
      }
      i = rd + rdLen;
    }
    final out = <MdnsCandidate>[];
    for (final s in srv) {
      final ip = aRecords[s.target.toLowerCase()];
      if (ip == null) continue;
      final instance = s.instance.split('.').first;
      out.add(MdnsCandidate(
        host: ip,
        port: s.port,
        name: instance.isEmpty ? null : instance,
      ));
    }
    return out;
  } catch (_) {
    return const [];
  }
}

// ---------------------------------------------------------------------------
// Discovery service
// ---------------------------------------------------------------------------

typedef PiCamProbe = Future<PiCamDevice?> Function(String ip, {String? name});
typedef PiCamMdns = Future<List<MdnsCandidate>> Function();
typedef PiCamSubnets = Future<List<String>> Function();

class PiCamNetworkDiscovery {
  PiCamNetworkDiscovery({
    this.onChanged,
    PiCamProbe? probe,
    PiCamMdns? mdns,
    PiCamSubnets? subnets,
    this.interval = const Duration(seconds: 60),
    this.concurrency = 32,
  })  : _probe = probe ?? probeHost,
        _mdns = mdns ?? queryMdns,
        _subnets = subnets ?? localSubnetHosts;

  final void Function()? onChanged;
  final PiCamProbe _probe;
  final PiCamMdns _mdns;
  final PiCamSubnets _subnets;
  final Duration interval;
  final int concurrency;

  List<PiCamDevice> devices = const [];
  String statusLine = 'PiCam network discovery starting…';
  Timer? _timer;
  bool _busy = false;
  bool _stopped = false;
  final Map<String, int> _misses = {};

  void start() {
    if (_timer != null) return;
    _stopped = false;
    unawaited(pollOnce());
    _timer = Timer.periodic(interval, (_) => unawaited(pollOnce()));
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }

  Future<void> pollOnce() async {
    if (_busy || _stopped) return;
    _busy = true;
    try {
      // mDNS candidates first (named, exact ports), then the
      // subnet sweep for Pis that don't advertise.
      final names = <String, String?>{};
      final candidates = <String>{};
      try {
        for (final c in await _mdns()) {
          // Only camera-shaped ports get verified; an _http
          // printer on 80 must not become a camera tile.
          if (c.port == 8554 || c.port == 8080) {
            candidates.add(c.host);
            names[c.host] = c.name;
          }
        }
      } catch (_) {
        // mDNS unavailable (firewall/no multicast): subnet
        // lane still runs; status below stays honest.
      }
      try {
        candidates.addAll(await _subnets());
      } catch (_) {}
      final hosts = candidates.toList();
      final found = <String, PiCamDevice>{};
      var next = 0;
      Future<void> worker() async {
        while (next < hosts.length && !_stopped) {
          final ip = hosts[next++];
          try {
            final d = await _probe(ip, name: names[ip]);
            if (d != null) found[d.ip] = d;
          } catch (_) {}
        }
      }

      await Future.wait([
        for (var w = 0; w < concurrency && w < hosts.length; w++) worker(),
      ]);
      if (_stopped) return;
      // Grace: a known camera missing one sweep (Wi-Fi blip)
      // keeps its tile; two consecutive misses remove it.
      final merged = <String, PiCamDevice>{...found};
      for (final old in devices) {
        if (found.containsKey(old.ip)) {
          _misses.remove(old.ip);
        } else if ((_misses[old.ip] = (_misses[old.ip] ?? 0) + 1) < 2) {
          merged[old.ip] = old;
        } else {
          _misses.remove(old.ip);
        }
      }
      devices = merged.values.toList()..sort((a, b) => a.ip.compareTo(b.ip));
      statusLine = devices.isEmpty
          ? 'No PiCam found on the LAN — start the Pi stream '
              '(docs/picam-setup.md); it tiles here automatically.'
          : devices.map((d) => '${d.label} found').join(' ');
      onChanged?.call();
    } finally {
      _busy = false;
    }
  }

  /// Local /24 hosts across up to 4 private/link-local IPv4
  /// interfaces (deduped).
  static Future<List<String>> localSubnetHosts() async {
    final hosts = <String>{};
    var subnets = 0;
    final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    for (final iface in ifaces) {
      for (final addr in iface.addresses) {
        final h = subnetProbeHosts(addr.address);
        if (h.isEmpty) continue;
        if (++subnets > 4) return hosts.toList();
        hosts.addAll(h);
      }
    }
    return hosts.toList();
  }

  /// One mDNS query round (2 s listen). Returns candidates;
  /// empty when multicast is blocked — never throws.
  static Future<List<MdnsCandidate>> queryMdns() async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.multicastHops = 1;
      final group = InternetAddress('224.0.0.251');
      for (final svc in ['_rtsp._tcp.local', '_http._tcp.local']) {
        socket.send(buildMdnsQuery(svc), group, 5353);
      }
      final out = <MdnsCandidate>[];
      final done = Completer<void>();
      final sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = socket!.receive();
        if (dg != null) out.addAll(parseMdnsResponse(dg.data));
      }, onError: (_) {
        if (!done.isCompleted) done.complete();
      });
      await Future.any(
          [done.future, Future<void>.delayed(const Duration(seconds: 2))]);
      await sub.cancel();
      return out;
    } catch (_) {
      return const [];
    } finally {
      socket?.close();
    }
  }

  /// Verify one host: RTSP 8554 preferred (lower latency),
  /// MJPEG 8080 fallback. Null when neither answers as video.
  static Future<PiCamDevice?> probeHost(String ip, {String? name}) async {
    final rtsp = await _probeRtsp(ip);
    if (rtsp != null) {
      return PiCamDevice(ip: ip, kind: PiCamKind.rtsp, url: rtsp, name: name);
    }
    final mjpeg = await _probeMjpeg(ip);
    if (mjpeg != null) {
      return PiCamDevice(ip: ip, kind: PiCamKind.mjpeg, url: mjpeg, name: name);
    }
    return null;
  }

  static Future<String?> _probeRtsp(String ip) async {
    for (final path in picamRtspPaths) {
      Socket? socket;
      try {
        socket = await Socket.connect(ip, 8554,
            timeout: const Duration(milliseconds: 350));
        final url = 'rtsp://$ip:8554$path';
        socket.write('DESCRIBE $url RTSP/1.0\r\n'
            'CSeq: 1\r\nAccept: application/sdp\r\n\r\n');
        final head = await _readHead(socket);
        if (head == null) return null; // port closed/filtered
        if (isRtspVideoResponse(head)) return url;
        // A real RTSP server answered (404 etc.): try next
        // path. Anything else on 8554: stop, not a camera.
        if (!head.startsWith('RTSP/')) return null;
      } catch (_) {
        return null;
      } finally {
        socket?.destroy();
      }
    }
    return null;
  }

  static Future<String?> _probeMjpeg(String ip) async {
    for (final path in picamMjpegPaths) {
      Socket? socket;
      try {
        socket = await Socket.connect(ip, 8080,
            timeout: const Duration(milliseconds: 350));
        socket.write('GET $path HTTP/1.0\r\nHost: $ip\r\n\r\n');
        final head = await _readHead(socket);
        if (head == null) return null;
        if (isMjpegResponse(head)) return 'http://$ip:8080$path';
        if (!head.startsWith('HTTP/')) return null;
      } catch (_) {
        return null;
      } finally {
        socket?.destroy();
      }
    }
    return null;
  }

  /// Read up to 8 KB or header end, 700 ms cap. Null on
  /// connect-level silence so callers stop probing the host.
  static Future<String?> _readHead(Socket socket) async {
    final buf = <int>[];
    try {
      await for (final chunk
          in socket.timeout(const Duration(milliseconds: 700))) {
        buf.addAll(chunk);
        if (buf.length >= 8192) break;
        final s = latin1.decode(buf, allowInvalid: true);
        if (s.contains('\r\n\r\n') &&
            (s.contains('m=video') || buf.length > 512)) {
          break;
        }
      }
    } catch (_) {
      // timeout/reset: judge whatever arrived
    }
    if (buf.isEmpty) return null;
    return latin1.decode(buf.take(8192).toList(), allowInvalid: true);
  }
}
