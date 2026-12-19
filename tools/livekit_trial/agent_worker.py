"""LiveKit agent participant: joins the LAN room for real.

Pipeline: room audio -> Whisper (local, if installed) -> deterministic
engine (confirm-first) -> Supertonic (local, if installed) spoken reply.
Honest stub: if Whisper/Supertonic are absent, the agent still joins,
answers data-channel transcripts with engine replies over the data
channel, and logs exactly which piece is stubbed. No cloud fallback,
ever: non-LAN URLs are refused.
"""
from __future__ import annotations

import asyncio
import ipaddress
import json
import os
import sys

from engine import DeterministicEngine
from mint_token import mint


def pipeline(transcript: str, engine: DeterministicEngine,
             speaker: str | None = None) -> str:
    return engine.handle(transcript, speaker=speaker).text


def is_lan_url(url: str) -> bool:
    if not url.startswith("ws://"):
        return False
    host = url.removeprefix("ws://").split(":")[0].split("/")[0]
    if host == "localhost":
        return True
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return False
    if ip.is_loopback:
        return True
    b = ip.packed
    return len(b) == 4 and (b[0] == 10 or (b[0] == 192 and b[1] == 168)
                            or (b[0] == 172 and 16 <= b[1] <= 31))


def _present(mod: str) -> bool:
    import importlib.util
    return importlib.util.find_spec(mod) is not None


async def run(url: str, token: str, run_seconds: float = 0) -> int:
    try:
        from livekit import rtc
    except ImportError:
        print("livekit rtc SDK not installed: pip install livekit "
              "(local only; no cloud fallback by design).", file=sys.stderr)
        return 3
    engine = DeterministicEngine()
    e2ee_key = os.environ.get("LIVEKIT_E2EE_KEY", "")
    if len(e2ee_key) < 16 or "change-me" in e2ee_key:
        print("Set LIVEKIT_E2EE_KEY (same shared key as the tile, "
              ">=16 chars) — agent will not join a room in plaintext.",
              file=sys.stderr)
        return 2
    room = rtc.Room()
    _opts = rtc.RoomOptions(encryption=rtc.E2EEOptions(
        key_provider_options=rtc.KeyProviderOptions(
            shared_key=e2ee_key.encode())))
    stt, tts = _present("whisper"), _present("supertonic")
    # Honest stub: audio transcription/speech are NOT wired yet even if
    # the packages exist; replies are text over the data channel.
    print(f"STT whisper={'installed, not wired' if stt else 'STUB'} "
          f"TTS supertonic={'installed, not wired' if tts else 'STUB'} "
          f"(data-channel transcripts, text replies)", flush=True)

    @room.on("data_received")
    def _on_data(packet) -> None:
        try:
            transcript = str(json.loads(packet.data.decode())
                             .get("transcript", "")).strip()
        except Exception:
            transcript = packet.data.decode(errors="replace").strip()
        if not transcript:
            return
        speaker = packet.participant.identity if packet.participant else None
        reply = pipeline(transcript, engine, speaker=speaker)
        print(f"[{speaker}] transcript received -> reply sent", flush=True)
        asyncio.ensure_future(room.local_participant.publish_data(
            json.dumps({"reply": reply, "tts": False}).encode(), reliable=True))

    @room.on("track_subscribed")
    def _on_track(track, publication, participant) -> None:
        print(f"track {track.kind} from {participant.identity} "
              f"({'Whisper would transcribe' if stt else 'STT stub'})",
              flush=True)

    await room.connect(url, token, _opts)
    print(f"AGENT JOINED (E2EE) room={room.name} "
          f"identity={room.local_participant.identity} "
          f"peers={len(room.remote_participants)}", flush=True)
    await room.local_participant.publish_data(
        json.dumps({"reply": "Outride agent online. Deterministic engine, "
                             "confirm-first.", "tts": False}).encode(),
        reliable=True)
    try:
        if run_seconds > 0:
            await asyncio.sleep(run_seconds)
        else:
            while room.connection_state == rtc.ConnectionState.CONN_CONNECTED:
                await asyncio.sleep(1)
    finally:
        await room.disconnect()
    print("AGENT LEFT", flush=True)
    return 0


def main() -> int:
    url = os.environ.get("LIVEKIT_URL", "ws://127.0.0.1:7880")
    if not is_lan_url(url):
        print(f"Refusing non-LAN LIVEKIT_URL: {url}", file=sys.stderr)
        return 2
    token = os.environ.get("LIVEKIT_AGENT_TOKEN", "")
    if not token:
        key = os.environ.get("LIVEKIT_API_KEY", "")
        secret = os.environ.get("LIVEKIT_API_SECRET", "")
        if not key or not secret or "change-me" in (key + secret):
            print("Set LIVEKIT_API_KEY/SECRET (local .env) or "
                  "LIVEKIT_AGENT_TOKEN.", file=sys.stderr)
            return 2
        token = mint(key, secret, "outride-agent",
                     os.environ.get("LIVEKIT_ROOM", "outride-trial"))
    return asyncio.run(run(url, token,
                           float(os.environ.get("AGENT_RUN_SECONDS", "0"))))


if __name__ == "__main__":
    raise SystemExit(main())
