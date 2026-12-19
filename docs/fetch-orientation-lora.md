# Fetch orientation cue from LoRa/Meshtastic connection (2026-12-17)

Jeremy direction: use the LoRa/Meshtastic connection direction
as the orientation cue for the purple Fetch dots — no compass
needed for this cue.

How it works honestly:
- A LoRa link alone gives NO bearing. RSSI/SNR give rough
  distance trend, never direction.
- Bearing comes from two GPS positions: Fetch ball position
  and the connected node/operator position (Meshtastic
  NodeInfo position, or operator_ref over LoRa). Bearing =
  great-circle initial bearing ball -> connected node.
- Cue: tick/wedge on the purple dot pointing toward the
  connected node, labelled with node name + distance. This
  orients the operator ("connection is that way"), it does
  NOT tell which way the ball's mmWave sensor faces — sensor
  facing still needs compass/placement heading for radar
  rotation. Do not rotate the radar scope from link bearing.
- Gates (existing operator-bearing rules): both fixes fresh
  (<60 s), separation >=20 m, else no cue — GPS jitter at
  short range makes bearing spin.
- Meshtastic positions are coarse/stale (minutes); label age.
  Direct LoRa operator_ref is fresher. Multi-hop: bearing is
  to the node whose position is used, not the RF path.
- Purple = Fetch marker (existing); green when meshed.
