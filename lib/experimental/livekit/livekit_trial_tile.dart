/// EXPERIMENTAL LiveKit trial tile — default OFF, LAN only, no cloud.
///
/// Self-hosted LiveKit SFU on the Alien/HP. EUD publishes mic/camera,
/// E2EE with a shared key distributed out-of-band. The agent participant
/// runs Whisper -> deterministic engine -> Supertonic; no LLM, and
/// consequential commands confirm first (tools/livekit_trial/engine.py).
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

class LiveKitTrialConfig {
  static const _enabledKey = 'livekit_trial_enabled';
  static const _urlKey = 'livekit_trial_url';

  /// Default OFF: nothing connects until the operator enables the trial.
  static Future<bool> enabled() async =>
      (await SharedPreferences.getInstance()).getBool(_enabledKey) ?? false;

  static Future<void> setEnabled(bool v) async =>
      (await SharedPreferences.getInstance()).setBool(_enabledKey, v);

  /// LAN/loopback ws:// only. Refuses cloud/public endpoints by construction.
  static bool isLanUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'ws') return false;
    if (uri.host == 'localhost') return true;
    final ip = InternetAddress.tryParse(uri.host);
    if (ip == null) return false; // IP literal only; no DNS lookalikes
    final b = ip.rawAddress;
    if (b.length != 4) return ip.isLoopback;
    return b[0] == 127 ||
        b[0] == 10 ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31);
  }

  static bool validE2eeKey(String k) =>
      k.length >= 16 && !k.contains('change-me');

  static Future<String> url() async =>
      (await SharedPreferences.getInstance()).getString(_urlKey) ??
      'ws://127.0.0.1:7880';

  static Future<void> setUrl(String v) async =>
      (await SharedPreferences.getInstance()).setString(_urlKey, v.trim());

  // Token + E2EE key are secrets: secure storage only, never prefs/logs.
  static const _secure = FlutterSecureStorage();
  static const _tokenKey = 'livekit_trial_token';
  static const _e2eeKey = 'livekit_trial_e2ee_key';
  static Future<String> token() async =>
      await _secure.read(key: _tokenKey) ?? '';
  static Future<String> e2eeKey() async =>
      await _secure.read(key: _e2eeKey) ?? '';
  static Future<void> clearSecrets() async {
    await _secure.delete(key: _tokenKey);
    await _secure.delete(key: _e2eeKey);
  }

  static Future<void> setSecrets({String? token, String? e2eeKey}) async {
    if (token != null && token.trim().isNotEmpty) {
      await _secure.write(key: _tokenKey, value: token.trim());
    }
    if (e2eeKey != null && e2eeKey.trim().isNotEmpty) {
      await _secure.write(key: _e2eeKey, value: e2eeKey.trim());
    }
  }
}

class LiveKitTrialTile extends StatefulWidget {
  const LiveKitTrialTile({super.key, this.token = '', this.e2eeKey = ''});
  final String token;
  final String e2eeKey;

  @override
  State<LiveKitTrialTile> createState() => _LiveKitTrialTileState();
}

class _LiveKitTrialTileState extends State<LiveKitTrialTile> {
  Room? _room;
  String _status = 'OFF (experimental)';

  bool _joining = false;
  Future<void> _join() async {
    if (_joining || _room != null) return;
    _joining = true;
    try { await _joinInner(); } catch (e) {
      if (mounted) setState(() => _status = 'Join failed: $e');
    } finally { _joining = false; }
  }
  Future<void> _joinInner() async {
    if (!await LiveKitTrialConfig.enabled()) {
      if (mounted) {
        setState(() => _status = 'Trial disabled — enable in settings first');
      }
      return;
    }
    final url = await LiveKitTrialConfig.url();
    if (!LiveKitTrialConfig.isLanUrl(url)) {
      setState(() => _status = 'Refused non-LAN URL: $url');
      return;
    }
    final token = widget.token.isNotEmpty
        ? widget.token
        : await LiveKitTrialConfig.token();
    final e2eeKey = widget.e2eeKey.isNotEmpty
        ? widget.e2eeKey
        : await LiveKitTrialConfig.e2eeKey();
    if (token.isEmpty) {
      setState(() => _status = 'No token saved — mint one on the host, paste in Settings');
      return;
    }
    if (!LiveKitTrialConfig.validE2eeKey(e2eeKey)) {
      setState(() => _status = 'Refused weak/placeholder E2EE key');
      return;
    }
    final keyProvider = await BaseKeyProvider.create();
    await keyProvider.setKey(e2eeKey);
    final room = Room(
      roomOptions: RoomOptions(
        adaptiveStream: true,
        dynacast: true,
        encryption: E2EEOptions(keyProvider: keyProvider),
      ),
    );
    try {
      await room.connect(url, token);
      await room.localParticipant?.setMicrophoneEnabled(true);
      await room.localParticipant?.setCameraEnabled(true);
    } catch (_) {
      // Never leak a live room (mic/camera publishing invisibly).
      await room.disconnect();
      await room.dispose();
      rethrow;
    }
    if (!mounted) {
      await room.disconnect();
      await room.dispose();
      return;
    }
    room.addListener(_onRoomChanged);
    setState(() {
      _room = room;
      _status = 'LIVE (LAN, E2EE) — ${room.remoteParticipants.length} peers';
    });
  }

  void _onRoomChanged() {
    if (!mounted || _room == null) return;
    setState(() => _status =
        'LIVE (LAN, E2EE) — ${_room!.remoteParticipants.length} peers');
  }

  Future<void> _leave() async {
    final room = _room;
    if (room == null) return;
    _room = null;
    room.removeListener(_onRoomChanged);
    if (mounted) setState(() => _status = 'OFF (experimental)');
    await room.disconnect();
    await room.dispose();
  }

  @override
  void dispose() {
    _room?.disconnect();
    _room?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final local = _room?.localParticipant;
    final videoTrack = local?.videoTrackPublications.firstOrNull?.track;
    final remoteTracks = <VideoTrack>[
      for (final p in _room?.remoteParticipants.values ?? const <RemoteParticipant>[])
        for (final pub in p.videoTrackPublications)
          if (pub.track is VideoTrack) pub.track! as VideoTrack,
    ];
    return Card(
      color: const Color(0xFF141414),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          title: const Text('LiveKit trial (experimental)',
              style: TextStyle(color: Colors.amber)),
          subtitle: Text(_status),
          trailing: ElevatedButton(
              onPressed: _room == null ? _join : _leave,
              child: Text(_room == null ? 'Join LAN room' : 'Leave')),
        ),
        if (videoTrack != null)
          AspectRatio(
              aspectRatio: 16 / 9,
              child: VideoTrackRenderer(videoTrack as VideoTrack)),
        for (final t in remoteTracks)
          AspectRatio(
              aspectRatio: 16 / 9, child: VideoTrackRenderer(t)),
      ]),
    );
  }
}
