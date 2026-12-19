# Tonight test — OAK-D Pro vision path (Dec 9, 2026)

**Goal:** a testable OAK feed into the Outride chat harness. The job
is motion-triggered WHAT + DIRECTION: when something MOVES in frame,
identify WHAT it is (object class only) and the DIRECTION it is
coming from (heading + inbound/outbound to the defended point). NOT
for distance — ranging is out of scope, and no range is shown or
voted on anywhere. The app side works with no model loaded
(rule-based "what do you see"); the live-detector leg depends on
getting RF-DETR onto the OAK-D Pro, which is the hard step — see
step 2. **No step here needs the sandbox.** Run everything on
Jeremy's PC, with the OAK-D Pro plugged in.

**What you need:** the OAK-D Pro (USB), this build of the app (chat
harness branch), Python 3.10+ on the PC, the bridge folder
`field_kit/vision_node/` from `outride-visionnode-build`
(`feature/oak-tonight-test`).

**Know before you start — the RVC2 gate (checked 2026-12-09).**
Luxonis's RF-DETR integration is **"Supported on: RVC4" only**
(docs.luxonis.com, "Roboflow RF-DETR", updated Nov 17, 2026): "the
current deployment workflow targets RVC4" and the final step "must run
on a machine that can access an RVC4 device", producing a
`.rvc4.tar.xz` run via `ParsingNeuralNetwork`. The OAK-D Pro is **RVC2**
(Myriad X). There is **no official RF-DETR-on-RVC2 path**. Step 2 is
an open attempt, not a guaranteed conversion. If it fails, step 2b is
the honest fallback (same RF-DETR detector, host compute, bearing-only)
— do NOT silently swap in another detector family.

**Know before you start — person exclusion.** The detector's
`person` class is filtered out at the bridge, the parser, and the
driver. A person in frame is NOT a track and is NOT reported as
one — so if you point the camera at yourself first, the VISION card
stays empty. That is correct behavior, not a bug. The camera itself
is still recognized: ask **"what camera is this?"** and it answers
even with nothing in view. For the motion tests below, use a car,
a chair, a dog — anything that is not a person.

---

## Step 0 — Mock smoke first (no camera needed, ~2 min)

Proves the sender + app ingest end to end before touching hardware.
If this fails, fix the network/app side — do not touch the camera.

```powershell
# In the bridge folder (field_kit/vision_node/):
python vision_bridge.py --backend mock --sensor-id bench-mock `
  --outride-host <PHONE-IP> --heading-deg 137 --ticks 30
```

- In the app: open **Radios & Networks**, make sure the **SENSOR BUS**
  driver is on (UDP 49160).
- Open **ASK OUTRIDE**. You should see a **VISION card** appear with
  `airplane 87%` rows marked **SIMULATED**, and the card should read
  **CAMERA LIVE**.
- Ask: **"what do you see"** — you should get a rule-based answer
  listing the simulated sighting and ending
  "Provisional — vision corroborates the RF tripwire, never replaces it."

**Pass:** VISION card shows, "what do you see" answers.
**Fail:** no card → check the SENSOR BUS driver is on and the phone IP
is right (`--outride-host` = the phone's IP on the same Wi-Fi).

## Step 0b — Discover the cameras (~1 min)

Before any live run, check what the bridge can see:

```powershell
python vision_bridge.py --list-cameras
```

- With the OAK-D Pro plugged in, it should list the OAK (DepthAI)
  and any other USB camera as a UVC device.
- With no camera plugged in, it prints "no cameras discovered" and
  exits 0 — that is the honest answer, not an error.
- A generic USB camera (not the OAK) is discovered the same way and
  runs on the host path (step 2b) with `--camera-index N` to pick
  which one.

**Pass:** the OAK (or the USB camera you plugged in) is listed.
**Fail:** nothing listed with a camera plugged in → USB/cable, not
the build.

## Step 1 — Plug in the OAK, install DepthAI (~5 min)

```powershell
pip install depthai
python -c "import depthai as dai; print(dai.__version__)"
```

- Plug the OAK-D Pro into USB. Windows should enumerate it (no driver
  install needed for DepthAI).
- Sanity: `python -c "import depthai as dai; print(dai.Device.getAllAvailableDevices())"`
  should list one device. If it lists nothing, check the USB cable/port
  (USB3 port, the OAK's own cable) — not the code.

**Pass:** one device listed. **Fail:** no device → USB/cable, not the build.

## Step 2 — Get the RF-DETR model onto the OAK (the hard step)

Fastest first: check the Luxonis Model Zoo for a ready RF-DETR Nano
archive (https://models.luxonis.com — RF-DETR Nano model card). If a
ready RVC2 archive exists there, download it and skip to step 3.

Otherwise, convert it yourself — RF-DETR Nano, 384×384, opset 17:

```powershell
pip install "rfdetr[onnx]"
python -c "from rfdetr import RFDETRNano; m = RFDETRNano(); m.export(output_dir='onnx_model', shape=(384,384), batch_size=1, dynamic_batch=False, opset_version=17, format='onnx')"
```

Then convert the ONNX to a DepthAI blob for RVC2 with ModelConverter
(`pip install modelconv`, `modelconverter` CLI — see
docs.luxonis.com/software/ai-inference/conversion). **Expect this to
be the step that fights you:** the transformer ops (MSDeformAttn,
windowed DINOv2 backbone) are exactly the kind that fail Myriad X
compilation, and the Luxonis tutorial needs a compatibility patch
even for RVC4. If the compile errors, note the exact error and go to
step 2b — do not keep re-running the same conversion hoping it changes.

**Pass:** you have a `rf-detr-nano.blob` (or an NN Archive the bridge
accepts). **Fail:** compile error → step 2b, and report the error
verbatim (it decides the next build).

## Step 2b — Fallback if the RVC2 compile fails: host inference (same detector)

Same RF-DETR, same license, host compute — the OAK-D Pro becomes a
plain USB camera. This path is also how any generic USB camera runs
(the UVC path: no onboard AI, detection on the host). You need the
`.onnx` from step 2 (or a pre-exported RF-DETR Nano ONNX — e.g.
Hugging Face `TexasInstruments/RF-DETR-Detection`).

```powershell
pip install onnxruntime opencv-python
python vision_bridge.py --backend jetson --onnx onnx_model/rfdetr-nano.onnx `
  --sensor-id oak-pro-1 --model rf-detr-nano `
  --outride-host <PHONE-IP> --heading-deg <CAMERA-HEADING-DEG> `
  --lat <CAMERA-LAT> --lon <CAMERA-LON>
```

(The backend is named `jetson` in the CLI — it is the host/ONNX path.
`--heading-deg` is the compass direction the camera faces;
`--lat/--lon` is the camera's position — both are needed for the
detection to report a heading and to corroborate RF tracks in the
fusion picture. Without them the sighting still shows, but its
heading and relation read as unknown. `--camera-index N` picks
which USB camera when more than one is plugged in.)

## Step 3 — Live OAK run (VPU path, if step 2 passed)

```powershell
python vision_bridge.py --backend oak --blob rf-detr-nano.blob `
  --sensor-id oak-pro-1 --model rf-detr-nano `
  --outride-host <PHONE-IP> --heading-deg <CAMERA-HEADING-DEG> `
  --lat <CAMERA-LAT> --lon <CAMERA-LON>
```

- If the OAK is not found, the bridge takes ~15 s on device search
  then raises `RuntimeError: No available devices` — check USB, not code.
- The bridge announces the camera on start (and every 30 s): ask
  **"what camera is this?"** in the harness — it should answer
  "Luxonis OAK-D Pro (DepthAI), detection runs on the camera" even
  before anything moves in frame.
- Point the camera at something it knows: a car, a chair, a dog.
  **Stock COCO weights report a small drone as `airplane`** — that is
  expected (COCO has no small-drone class). Never read `airplane` as
  a drone ID. A person in frame produces NOTHING (person exclusion)
  — see the note at the top.

**Pass:** real (non-SIMULATED) rows appear on the VISION card when
something moves.
**Fail:** bridge errors on start → paste the exact error; the
DepthAI v3 pipeline shapes were verified against depthai 3.13.0 in
the sandbox, but the assembled pipeline has never run on a real OAK.

## Step 4 — Ask it what it sees

In ASK OUTRIDE, with something moving in frame:

- **"what do you see"** → should name the object class, the
  direction (compass bearing + movement), and — when the object is
  crossing and the camera heading is set — an apparent heading and
  an inbound/outbound relation to the defended point. No range is
  ever mentioned: if you see a range figure anywhere, that is a bug.
- **"what camera is this?"** → the recognized camera: what it is,
  what it can do, what it sees, and its settings as the app knows
  them. Settings live on the bridge command line, not in the app —
  the answer says so.
- The VISION card should show the same rows, marked **PROVISIONAL**,
  with a camera line ("Camera: Luxonis OAK-D Pro (onboard AI)").

## Step 5 — Motion + direction bench (~10 min)

Record these — they are the proof, and they go in
`field_kit/vision_node/BENCH.md`. Use a car or a chair on wheels, not
a person (person exclusion). The defended point must be set in the
app (drag it on the map) and the camera heading + position must be
passed on the bridge command line, or heading/relation read as
unknown — that is honest, not a bug.

1. **Static scene → nothing.** Camera on, nothing moving: no rows
   on the card, "what do you see" says "Nothing in the camera's
   view right now." If rows appear with a static scene, the motion
   gate is not holding — report it.
2. **Walk/drive across the frame:** movement should read
   **crossing left** or **crossing right**, and (with the camera
   heading set) an apparent heading ≈ camera heading ± 90°.
3. **Toward/away from the defended point:** move the object so its
   bearing converges on the defended point's bearing from the
   camera → **INBOUND**; diverging → **OUTBOUND**. Crossing with
   steady angular distance → **TRANSITING**; steady bearing →
   **HOLDING**.
4. **Bearing check:** surveyed target or a compass at known azimuths
   across the field of view. `bearing_deg` should match within ±25°.
   Record the actual error.
5. **False alarms:** one hour with nothing in frame — count false
   detections.

## Honest expectations (read before you judge it)

The layer does motion-triggered WHAT + DIRECTION, nothing more. It
does not measure distance, it does not identify people (a person in
frame is deliberately not a track), and a single camera cannot tell
a head-on approach from a stationary object — an object coming
straight at the camera reads as holding/unknown, because the box
size is never used as a range proxy. Direction is a bearing trend,
not a measured velocity. RF-DETR Nano runs at 384×384 on a 69°
HFOV — small, far objects are few pixels and the detector will miss
them; that is the pixel budget, not a fault. Do NOT expect
long-range drone detection from these pixels.

## What counts as pass/fail for tonight

- **PASS (full):** steps 0–5 green on the VPU path — real detections
  on motion, correct "what do you see" (what + direction, no range),
  correct camera answer, bench checks 1–3 behave as written.
- **PASS (degraded, still a good night):** steps 0–5 green on the
  host path (2b) — the feed, the card, and the answers all work;
  the RVC2 compile is the only open item, reported with its error.
- **FAIL:** step 0 fails (app/ingest problem — report it, the camera
  is innocent), or neither the VPU nor the host path produces a
  detection on motion (report both errors verbatim).

## What is NOT proven yet (say it plainly)

- DepthAI v3 pipeline construction and first live run on a real
  OAK-D Pro (verified against the installed API only, no camera
  in the sandbox) — including the new RGB stream the motion gate
  reads (if it fails to build, the gate stays closed and the bridge
  reports nothing, which is visible immediately, not silent).
- RF-DETR blob conversion for RVC2 (no blob exists; the official
  Luxonis flow is RVC4-only).
- Motion gate on a real scene (static vs moving), person exclusion
  on real detector output, UVC enumeration with a real camera
  (`--list-cameras`), camera announce end to end.
- Bearing calibration, sustained detection behaviour for a real
  moving object, motion-trigger evaluation rate vs frame rate.
- Qwen model download/inference (tonight runs on the rule-based
  fallback — by design).
- In-app Android OTG UVC (not built; the stock Flutter camera plugin
  does not check out for external cameras — the app recognizes
  cameras the bridge announces, it does not enumerate the phone's
  USB bus).
