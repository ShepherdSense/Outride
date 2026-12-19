# remoteid-sentinel bridge (EXPERIMENTAL)

`remoteid` (MIT) + `remoteid-sentinel` (MIT OR Apache-2.0) are
Rust libraries, not daemons — they decode/grade ASTM Remote ID
from raw frames and emit nothing on any wire. An operator-built
sidecar wrapping those crates writes decoded tracks + advisory
trust verdicts as JSON lines; this bridge validates and forwards
them to the Outride app on UDP 49160 as `cooperative_track`
datagrams. Suspicious/spoofed claims earn no corroboration in
the app (advisory grading; nothing is downgraded). Decode/grade
only — never wire the encoder/transmit path. Untested live.

    sentinel-sidecar | python3 sentinel_bridge.py --host <app-ip>
    python3 sentinel_bridge.py --simulate fixtures/sample.jsonl
    python3 -m unittest test_sentinel_bridge -v

Enable "Remote ID sentinel grading" in Outride Settings (default
off) or tap LISTEN on its home row. The app also runs an
advisory consistency grader (implausible position jumps, many
identities on one operator position) over cooperative feeds.
