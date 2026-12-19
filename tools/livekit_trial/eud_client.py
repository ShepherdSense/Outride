import asyncio, json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mint_token import mint
from livekit import rtc
async def main():
    key, secret = os.environ["LIVEKIT_API_KEY"], os.environ["LIVEKIT_API_SECRET"]
    e2ee = os.environ["LIVEKIT_E2EE_KEY"]
    room = rtc.Room()
    _opts = rtc.RoomOptions(encryption=rtc.E2EEOptions(
        key_provider_options=rtc.KeyProviderOptions(shared_key=e2ee.encode())))
    replies=[]
    @room.on("data_received")
    def _d(p): replies.append(p.data.decode()); print("EUD GOT:", p.data.decode(), flush=True)
    await room.connect(os.environ.get("LIVEKIT_URL","ws://192.168.1.6:7880"),
                       mint(key, secret, "eud-1", "outride-trial"), _opts)
    print(f"EUD JOINED (E2EE) peers={[p.identity for p in room.remote_participants.values()]}", flush=True)
    await asyncio.sleep(1)
    await room.local_participant.publish_data(json.dumps({"transcript":"set sensitivity to 70"}).encode(), reliable=True)
    await asyncio.sleep(2)
    await room.local_participant.publish_data(json.dumps({"transcript":"confirm"}).encode(), reliable=True)
    await asyncio.sleep(2)
    await room.disconnect()
    ok = any("Set sensitivity to 70?" in r for r in replies) and any("Confirmed" in r for r in replies)
    print("EUD TEST", "PASS" if ok else "FAIL", flush=True)
asyncio.run(main())
