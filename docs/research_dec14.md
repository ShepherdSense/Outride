# Dec 14, 2026 research-sweep items (experimental, MEASURE/DOCUMENT)

Defensive-only, corroboration-only. RF tripwire stays detection
authority. Implemented in `lib/services/research_dec14.dart`,
default OFF (`kResearchDec14Enabled = false`), tests in
`test/research_dec14_test.dart`.

1. **Mixed-cycle RSS audit** — Janssens, Berkvens & Bellekens,
   *Data* 2026, 11(1), 21 (read in full). Buffered per-node RSS can
   silently mix measurement cycles in one assembled frame (lower
   node IDs current cycle, higher IDs previous). `RssFrameAudit`
   reports per-link age, age spread, and stale links; pass bar:
   max spread ≤ 1 cycle, no stale links. Counting REJECTED; the
   CC-BY per-link dataset is a validation asset, not a tracker input.
2. **Emission/Remote-ID bench scoring** — Dalkıç, Preprints.org
   202612.0866 (read in full, not peer-reviewed). `EmissionBenchScorer`
   scores E1 identity / E2 traffic-timing / E4 PHY separately with a
   mandatory busy-AP negative soak (the paper's "busy Wi-Fi means
   drone" shortcut: withheld home AP called drone 0.66 of windows).
   Pass: ≥0.90 corroboration recall, ≤1 false cue/hr, held-out AP
   false-label ≤5%. REJECTED: transformer recogniser, rotating-Yagi
   cueing, identity-alone authority. Emission/Remote ID stays
   corroboration-only, never a veto.
3. **Cross-link consistency guard** — Kortz et al., arXiv:2611.32386
   (body UNREAD; threat awareness only, no how-to). `CrossLinkGuard`:
   a single-link-only (or single-group) disturbance is corroboration
   only and must never reach tripwire authority; high confidence
   needs ≥2 spatially separated, geometry-consistent links.
   Disagreement is logged as a possible-spoof indicator. Bench pass
   bar: 0/≥100 single-link-only injections reach authority.
4. **BFI EMCON/vendor note** — Xiao et al., NDSS 2025, "Lend Me Your
   Beam" (read in full). Plaintext beamforming feedback leaks moving
   and stationary occupancy to a passive sniffer (~88.3% balanced
   accuracy at 20 m through a wall; TPR 82.7% / TNR 96.7%).
   Encryption/MAC randomisation do not stop it. AP-side obfuscation
   defense is **paper-only** (89.7% → ~51% attack accuracy in the
   authors' evaluation, comms impact simulation-only) — no fielded
   product. Actions: minimise friendly BFI-emitting Wi-Fi near the
   team, prefer wired/disable beamforming where the mission allows,
   and ask vendors: "Does your AP obfuscate BFI, or can beamforming
   feedback be disabled?"
