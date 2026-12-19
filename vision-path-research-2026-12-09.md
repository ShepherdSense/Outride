# Vision path research — Dec 9, 2026 (for tonight's OAK-D Pro test)

Decided path (Jeremy's calls, Dec 9): OAK-D Pro + RF-DETR detector beside the Qwen2.5-1.5B talker. No VL model swap. Job: motion-triggered, identify WHAT it is + DIRECTION it's coming from (heading/inbound-outbound), NOT distance. Corroboration only, RF tripwire stays detection authority. Object class only, never a person. Generic UVC discovery: any USB camera plugged in must be recognized.

## Why the VL swap stays a fallback, not tonight's build (verified live on Hugging Face, Dec 9)

- Qwen2.5-VL-3B-Instruct GGUF exists at `ggml-org/Qwen2.5-VL-3B-Instruct-GGUF`: Q4_K_M 1.93 GB, Q8_0 3.29 GB. A separate mmproj file is REQUIRED under llama.cpp: `mmproj-Qwen2.5-VL-3B-Instruct-Q8_0.gguf` 845 MB or f16 1.34 GB. Recommended pair ≈ 3.27 GB download.
- No verified abliterated VL GGUF + mmproj pair exists. `saidutta69/Qwen2.5-VL-3B-Instruct-heretic` GGUFs are explicitly text-only (no vision tower/projector); safetensors carry vision but not as GGUF.
- Phone feasibility marginal: ~4.5–5.5 GB resident (backbone + mmproj + KV), single-digit tok/s expected on a mid-range phone CPU, seconds per frame for vision encode. No verified Android tok/s figure found.
- llama.cpp supports Qwen2.5-VL vision natively via mtmd now; whether the Flutter llama.cpp binding exposes mtmd on Android is UNVERIFIED.
- bartowski has NO Qwen2.5-VL-3B GGUF repo (text-only 3B only).

## RF-DETR beside the talker (the decided path)

- Nano: 30.5M params, 384×384, 48.4 COCO AP50:95, 2.3 ms on T4 TensorRT FP16. Small: 32.1M params, 512×512, 53.0 AP, 3.5 ms. Apache 2.0.
- Mobile route: TFLite export is experimental/WIP per Roboflow docs; ExecuTorch/XNNPACK better documented — ~80.74 ms end-to-end (~12.4 FPS) on an ARM CPU edge proxy. Phone GPU-delegate/NNAPI speed UNVERIFIED. Nano at ~10–12 FPS on CPU is realistic for a motion-triggered (not every-frame) design.
- Hands the talker per-frame {COCO class, confidence, bounding box}; Qwen turns boxes into "what + direction".
- Starting point: Dec 5 OAK-D Pro + RF-DETR hub services (head `59af0f5`), docs/tests only, never run on real hardware. Bridge on disk: `~/workspace/outride-integrations-v2-build/outride-open-sdk-integrations/field_kit/oak_depthai_bridge/` (`oak_bridge.py`, `RUN_OAK_BRIDGE.bat`, `requirements.txt`, `test_oak_bridge.py`).

## Camera feed paths (verified Dec 9)

- Phone camera: solved — Flutter `camera` plugin `startImageStream` yields frames; `flutter_native_ml` does zero-copy native resize into TFLite input.
- Tapo C10 RTSP: needs a SEPARATE Camera Account in the Tapo app (cloud login does NOT work for RTSP — the classic 401 cause; also avoid `@`/`:` in the password). URL `rtsp://user:pass@<ip>:554/stream1` (2K) / `/stream2`. Flutter has no native RTSP — needs FFmpeg platform-side, libVLC, or a local proxy. Most plumbing of the three.
- USB camera: `flutter_ffi_uvc` (libuvc, Android + Windows + Linux + macOS) does discovery, permission, preview, raw frames. Caveat: OAK-D Pro is not a plain UVC camera for depth/AI — full pipeline needs DepthAI SDK; whether its RGB stream also presents as plain UVC is UNVERIFIED; DepthAI-on-Android specifics UNVERIFIED (Luxonis ships a depthai-android library, state not verified).

## Still open

- Which host runs tonight's test — Windows PC or Android phone? The existing bridge is Python/DepthAI with `RUN_OAK_BRIDGE.bat` (Windows). If the OAK plugs into the phone instead, that's the Android USB-host + DepthAI-Android path, the main unverified risk in the plan.
