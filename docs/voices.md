# Chat harness voices

Spoken replies in the chat harness speak in one of two voices —
**Roscoe** (male default) and **Roscoe (female)** — through one of
two engines: on-device neural Kokoro, or the OS system TTS as a
fallback. The picker lives on the chat page under the header; the
selection persists across restarts (SharedPreferences key
`chat_voice_profile_id`).

## Jeremy's call (Dec 9, 2026)

Decent voice, not robotic, similar to Roscoe — Southern American,
mid-pitched, steady pace, warm. On-device neural TTS; Kokoro is the
proven local one. Plus a female version with the same feel as a
picker option.

**Honest limit: Roscoe's exact Muse-app voice is NOT portable into
the app.** The goal is the same feel, not an exact copy. Nothing
here clones a voice.

## The picks

| Profile | Kokoro voice | Evidence |
| --- | --- | --- |
| Roscoe (default) | `am_michael` | American male, Overall Grade **B**, Target Quality B, **H hours** (1–10 h) training — tied for the best grade of any American male voice in the canonical table |
| Roscoe (female) | `af_heart` | The **only grade-A voice in the whole Kokoro table** (Overall Grade A, ❤️ trait, HH hours training) — the flagship Kokoro voice |

Source: [hexgrad/Kokoro-82M VOICES.md](https://huggingface.co/hexgrad/Kokoro-82M/blob/main/VOICES.md),
read 2026-12-09. The table grades voices by target quality,
training duration, and overall grade. **It carries no personality
metadata** — no Kokoro voice is documented as warm, Southern, or
steady, and no source we checked describes the voices' characters
beyond the grades. So the picks are by documented grade +
training duration, and the warm/steady feel is tuned with
playback speed (1.0 — Kokoro's natural rate), not a voice trait.

- The three best American male voices are tied at the same grade
  (`am_michael`, `am_fenrir`, `am_puck` — all B / C+ / H hours).
  There is no documented differentiator between them, so
  `am_michael` is the pick and the other two are one-id swaps away
  in `lib/services/chat_voices.dart`.
- Both profiles use the same 1.0 speed, so the female voice has
  the same steady feel as the male one.
- Kokoro voices perform best on 100–200 tokens; harness replies
  are short, so very short utterances may sound slightly weaker
  than long ones (documented in VOICES.md).

## Engines and the fallback rule

Engine selection, in `lib/services/chat_voices.dart`
(`ChatVoiceManager`):

1. **Kokoro** (`KokoroVoiceEngine`, `lib/services/chat_voices_kokoro.dart`)
   when its model assets are present AND the engine initialized.
2. **System TTS** (`SystemTtsVoiceEngine`, `flutter_tts`) otherwise
   — or mid-utterance if a Kokoro speak fails.

Never a crash, never silence without telling the operator which
engine is speaking: the chat header line shows
`VOICE ROSCOE (KOKORO)` or `VOICE ROSCOE (SYSTEM TTS)`, and the
voice row under the header adds `(KOKORO MODEL NOT INSTALLED)`
while the model is absent. The system engine cannot reproduce a
Roscoe-style voice — it speaks with whatever voices the OS ships —
so while it is active the voice is the OS's, at the natural 1.0
rate.

## Kokoro model assets: model downloads, voices bundle

The two files the package needs take DIFFERENT routes, because
the package loads them differently (read from the real 0.2.0+1
source — `lib/src/onnx_model_runner.dart` and `lib/src/kokoro.dart`):

- **Model — download on first run, NOT bundled.** The runner
  treats a path starting with `assets/` as a bundle asset and any
  other path as a plain file (`createSession(modelPath)`), so the
  310 MB model lives in the app documents dir and the engine is
  pointed at that file — the same pattern as the Qwen GGUF.
  `KokoroAssetStore` (`lib/services/chat_voices_kokoro.dart`)
  provisions it: downloaded file first, bundled
  `assets/kokoro-v1.0.onnx` second (for a build that ships one),
  else a one-time download with progress, connect/stall timeouts,
  partial-file cleanup, and a size + SHA-256 check before the
  file is trusted. Download source:
  - `kokoro-v1.0.onnx` (325,532,387 bytes, SHA-256
    `7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5`)
    —
    <https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx>
  - On disk: `<documents>/kokoro/kokoro-v1.0.onnx`. The model
    file itself was verified 2026-12-09: it loads in real ONNX
    Runtime with the inputs the Dart runner expects (`tokens`
    int64 `[1, sequence_length]`, `style` float `[1, 256]`,
    `speed` float `[1]`, output `audio` float).
  - (kokoro-onnx publishes no hash, so the SHA-256 above is the
    value measured from that download — a later download that
    does not match it is rejected and deleted.)
- **Voices — bundled asset, two voices only.** `Kokoro` reads
  the voices file with `rootBundle.loadString` — asset-bundle
  only, no file-path branch — so `assets/voices.json` IS in the
  tree and declared in pubspec.yaml. It holds only `am_michael`
  and `af_heart` (5,596,062 bytes): the full 54-voice conversion
  is 150,959,081 bytes and the harness never asks for another
  voice id. Convert from the release binary with the script from
  the `kokoro_tts_flutter` README, keeping only the two voices:

```python
import numpy as np
import json

data = np.load("voices-v1.0.bin")
# voices-v1.0.bin:
# https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin
# (28,214,398 bytes, 54 voices)
subset = {k: data[k].tolist() for k in ["am_michael", "af_heart"]}
with open("assets/voices.json", "w") as f:
    json.dump(subset, f)
```

  (Full conversion — all 54 voices, 144 MB, NOT shipped:
  `all_voices = {k: v.tolist() for k, v in data.items()}`.)
- **Tokenizer files — bundled, copied from the package.** The
  tokenizer loads `assets/tokenizer_vocab.json` and
  `assets/lexicon.json` by plain asset key, but the package's own
  copies do NOT satisfy them: a package's declared assets bundle
  under `packages/kokoro_tts_flutter/assets/...`, while the
  tokenizer asks for the bare `assets/...` key. So the host app
  ships both files itself — copied verbatim from the package
  (`~/.pub-cache/hosted/pub.dev/kokoro_tts_flutter-0.2.0+1/assets/`)
  into `assets/` (1,381 + 907 bytes) and declared in
  pubspec.yaml. Without them the tokenizer init throws and the
  engine never becomes available, even with the model present.

(An int8-quantized model, `kokoro-v1.0-int8.onnx`, is also
supported by the package via `KokoroConfig(isInt8: true)`; the
engine defaults to the full model.)

## Package status — RESOLVES, engine WIRED, model downloads on first run (Dec 9, 2026)

`kokoro_tts_flutter: ^0.2.0+1` is listed in pubspec.yaml. It is a
real package (stable, published 2025-07-07; verified on pub.dev
2026-12-09, archive SHA-256
`e97033f43254b00874f018e297ddd4a8b948af283d9e160edc7c835405b4f5a7`).
It **resolves here**: the package is in the local pub cache,
pinned in `pubspec.lock`, and `flutter analyze` on the engine
files is clean. (An earlier draft of this doc said it was blocked
— the egress proxy did 403 pub.dev at first, but the cache
already held the package and its dependencies.)

What is done, and what is still missing:

- **Wiring: DONE.** `ChatVoiceManager(kokoroEngine:
  KokoroVoiceEngine())` — the chat page builds its manager with
  the engine (`lib/screens/chat_harness_screen.dart`), and the
  manager probes `available` at init and falls back on its own.
- **Voices + tokenizer assets: DONE.** `assets/voices.json`
  (two-voice subset, 5.3 MB), `assets/tokenizer_vocab.json`,
  `assets/lexicon.json` are staged and declared in pubspec.yaml
  (see above).
- **Model provisioning: DONE in code, not yet run live.**
  `KokoroAssetStore` + `KokoroVoiceEngine.ensureModelReady()`
  download the 310 MB model into `<documents>/kokoro/` on first
  run, verified by size + SHA-256. The download is NOT triggered
  by the probe — `available` only checks what is already there —
  so the harness stays system-TTS until someone asks for the
  model.
- **Screen affordance: DONE.** The page holds the engine in
  `_kokoroEngine` (`lib/screens/chat_harness_screen.dart`) and
  shows `_kokoroDownloadButton()` beside the Qwen button while
  the model is absent (same shape: text button →
  `ensureModelReady`, progress on the button, CANCEL while
  downloading via `KokoroVoiceEngine.cancelDownload()`), then
  re-probes with `await _voiceManager.init()` and `setState`
  once the download lands. No other code changes were needed:
  the manager probes `available` at init and the engine resets
  its probe after provisioning.

- **Still unproven: a live run.** The Dart engine has never
  initialized against real ONNX Runtime on any platform from
  this tree: `flutter test` cannot load the native plugin (the
  method channel is unimplemented in the test harness, so the
  engine reports unavailable there by design), and no device /
  Windows run has happened yet. What IS proven: the staged
  assets resolve through the bundle in tests, the store's
  download/copy/verify logic passes with fakes, and the
  downloaded model file loads in real ONNX Runtime (see above).
  Until a live run proves Kokoro speaks on the target machine,
  treat on-device Kokoro as built, not live.

## Windows: UNVERIFIED

The package's Android path is the proven one (its integration
tests target Android). Windows support is inherited only from
`flutter_onnxruntime`, which lists windows — it has never been
run on this tree. Until a live Windows run proves Kokoro speaks
there, treat Windows Kokoro as unproven and expect system TTS on
the Windows PC. This is the same honesty rule as the Qwen model:
built, not live, until run.

## Files

- `lib/services/chat_voices.dart` — profiles, picker, manager,
  system-TTS engine, `ChatVoiceSynthesizer` adapter,
  `kokoroWavBytes` encoder. No Kokoro import; always compiles.
- `lib/services/chat_voices_kokoro.dart` — the real Kokoro engine
  (`KokoroVoiceEngine`, wired) plus `KokoroAssetStore`, the
  download-or-stage provisioning (downloaded model file first,
  bundled asset second, one-time download with size + SHA-256
  verification). Built and analyzing clean; speaks once the model
  is downloaded (see above).
- `assets/voices.json` — bundled two-voice subset (5.3 MB).
- `assets/tokenizer_vocab.json`, `assets/lexicon.json` — bundled
  tokenizer files, copied from the package (see above).
- `lib/screens/chat_harness_screen.dart` — voice picker row +
  header engine label; spoken replies route through the manager.
- `test/chat_voices_test.dart` — profiles, persistence, fallback,
  WAV header, asset-store provisioning, staged-asset resolution,
  and the picker widget test. Needs no model and no network.
