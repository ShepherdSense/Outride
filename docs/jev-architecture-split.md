# Jev architecture split: Windows hub vs mobile/EUD (design)

Status: shadow trial built (default OFF, log-only). This doc is
the split that applies **if the trial earns it**. Nothing here
authorizes actuation; that is a separate decision gated on
shadow-log precision (see `tools/jev_trial/README.md`).

## Principle

The heavy model lives in exactly one place: a sidecar process
beside the Windows hub build (the Alien), where there is GPU,
power, and cooling. The mobile/EUD build stays light: no model
bundled, no model loaded, no model downloaded. Offline, every
build is exactly today's deterministic engine.

```
Windows hub (Alien)                          Mobile / EUD (phone)
┌──────────────────────────────┐             ┌────────────────────────┐
│ Outride (Flutter)            │             │ Outride (Flutter)      │
│  rules first ──► ParsedUnknown│   LAN      │  rules first ──► Unknown│
│        │ shadow query         │◄──────────►│        │ shadow query   │
│  Jev sidecar (separate proc) │  http LAN   │  (thin client only)    │
│   DeBERTa-v3 frozen + our    │  /v1/       │  no weights, no GPU    │
│   decision head, GPU         │  systemone  │  fail-open to rules    │
└──────────────────────────────┘             └────────────────────────┘
```

## Windows hub build

- Sidecar: `tools/jev_trial/serve_shim.py` today (hash head
  only — there is no real-backbone serving path yet; the
  DeBERTa trainer exists, a sidecar server does not). Separate process,
  separately installed — **not** bundled
  into the Flutter app on any platform, so app size and startup
  never carry the model.
- Binds loopback by default; LAN bind is an explicit operator
  choice on the hub (`--host <LAN IP>`), same posture as the
  LiveKit trial server. The shim refuses `0.0.0.0`/public binds
  in code, and the app never follows redirects from the hub.
  No cloud, no provider keys, operator words never leave the
  local network. No auth on the shim: any LAN device can query
  it (it actuates and logs nothing), so LAN trust is assumed.
- GPU decision model: frozen backbone inference + tiny head;
  expected single-digit-ms to tens-of-ms per query on hub GPU
  (unmeasured — measure during trial, do not quote until then).
- The hub's own Outride talks to `http://127.0.0.1:8791`.

## Mobile / EUD build

- **Never bundles or loads a heavy model.** Enforced in code
  by the wired builder gate `jevDeciderUsableOnPlatform()`
  (`lib/services/chat_decider.dart`, unit-tested): Windows hub
  may use loopback/LAN, mobile may use a non-loopback LAN hub
  only (a loopback URL on mobile — implying a local sidecar —
  is refused and the producer stays rules-only), web/other
  platforms get no decider at all. No model asset exists in
  `pubspec.yaml` (unit-tested), and the decider client is plain
  HTTP with no inference code.
- Hub-assisted when on the LAN: `OUTRIDE_JEV_HUB_URL` points at
  the hub; the phone sends the same typed Choice/Score/Noul
  query and logs the shadow verdict. Default is **unset = off**.
- Fail-open offline: hub unreachable / timeout (2 s) / malformed
  answer → deterministic reply, logged as `fail_open`. The
  operator never sees a decider error and never waits on one
  beyond the timeout on an already-unknown input.
- URL safety: only loopback / RFC1918 / `.local` http endpoints
  are accepted (`JevDeciderConfig.hubEndpoint`); a public URL is
  refused, so operator words cannot be sent off-LAN by config
  mistake. No credentials in URL.

## Shared contract (both builds)

- Rule-first: guards, confirmations, known commands never reach
  the decider. Only `ParsedUnknown` is offered.
- Shadow only in this build: decider output reaches the log,
  never the executor, at any confidence. Confirm-first
  (`jevNeedsConfirm`) is recorded in every shadow entry; the
  explicit-intent gate applies to setting/sensitivity mutations
  (its designed scope — read-only/report paraphrases are what
  the decider exists to catch) and is recorded likewise. Both
  would still apply if actuation is ever approved.
- Candidates exclude `run_dart`, `chat`, secret/trust settings,
  simulated mode, and non-bool settings, on both platforms —
  the candidate builder is shared Dart, not per-platform.
- Toggle default OFF, human-tap only, not voice-settable, and
  cannot be pre-armed ON in a build with no usable hub. Shadow
  log is capped (5,000 entries, oldest dropped) since it
  carries raw operator words.

## If the trial goes well (future, separately approved)

1. Train DeBERTa-v3-large head (Microsoft US, MIT, 435M;
   Granite-350M / OLMo-2-1B alternates in the trainer) on
   shadow-log-labeled real inputs; audit
   calibration + order-flip + threshold precision on held-out
   real data; compare vs Laya on the same set.
2. Only then discuss actuation for a narrow, confirm-first
   subset (e.g. read-only intents first), still rule-first,
   still fail-open, still never ambient, still never
   secret/trust/run_dart/chat.
3. Packaging: hub installer ships sidecar + weights beside the
   Windows build; mobile store build unchanged except the thin
   client already present. Version the head with the app;
   mismatched label space = decider disabled (checkpoint label
   assert in the shim, candidate validation in the app).
