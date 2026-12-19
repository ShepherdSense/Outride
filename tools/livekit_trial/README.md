# LiveKit trial (EXPERIMENTAL, default OFF, LAN only, no cloud)

Self-hosted LiveKit SFU (Apache-2.0) on the Alien/HP LAN. No LiveKit Cloud,
no Inference, no provider keys. The "LLM slot" is Outride's deterministic
engine: Whisper (local STT) -> deterministic command parser (confirm-first
for consequential changes) -> Supertonic (local TTS). No loaded LLM.

## Layout
- `docker-compose.yml` + `livekit.yaml` — single-node server, LAN bind.
  Keys come from `.env` (generate locally, never commit): see `.env.example`.
- `mint_token.py` — local JWT minter (HS256, stdlib only).
- `engine.py` — deterministic command core + confirm-first gate (testable).
- `agent_worker.py` — agent participant that joins the room for real
  (`pip install livekit`): data-channel transcripts -> deterministic
  engine -> reply; Whisper/Supertonic NOT wired yet (honest STUB log;
  data-channel transcripts, text replies). Agent joins with E2EE
  (LIVEKIT_E2EE_KEY env, same shared key as tile) or refuses. Never calls cloud.
- `airgap_check.py` — verifies config contains no cloud endpoints and the
  server URL is LAN/loopback.

## Run (Alien/HP)
1. Copy `.env.example` to `.env`, set strong local keys + LAN IP.
2. `docker compose up -d` (or run the single `livekit-server` binary with
   `--config livekit.yaml`).
3. Mint a token: `python mint_token.py --identity eud-1 --room outride-trial`
4. Flutter tile is wired into Settings -> "LiveKit team comms —
   EXPERIMENTAL" (default OFF): enable, set ws://LAN-IP:7880, paste the
   minted token + E2EE key (secure storage), Save, Join LAN room.
   It refuses non-LAN URLs and weak E2EE keys.
5. Air-gapped test: unplug WAN, keep LAN; room + agent must still work.
   `python airgap_check.py` must pass before the test.

## Honest limits
- E2EE: media/data encrypted client-to-client; signaling still hits the
  local server. Shared key must be distributed out-of-band.
- Whisper tiny.en is English-only. Supertonic model must be present locally.
- Confirmed commands are recorded, NOT yet applied to Outride settings.
- Agent worker unverified until run against the real server + EUD.
