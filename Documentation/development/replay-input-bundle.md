# Experimental fixed-tick replay input

`ReplayInputBundle` stores up to 36,000 ticks and 8,192 ordered input events,
with at most 256 events per tick. A caller supplies a 20-byte engine ID, 32-byte
asset ID, rate from 1 to 240 ticks per second, tick count and seed. IDs are
opaque caller-owned bytes and are equality checks, not authentication. Do not
put private data in them. The caller owns the action bindings, initial input
state, simulation, fixed-step and overload policy.

## Wire versions

Both versions use big-endian header fields: magic, engine ID, asset ID, UInt16
tick rate, UInt32 tick count, UInt16 event count and UInt64 seed. A 32-byte
SHA-256 checksum follows the event records and covers all preceding bytes. There
is no padding or trailing data. Decode validates the whole bounded record before
returning a bundle.

Version 1 uses magic `AEGRPL01` and stores keyboard events as seven bytes each:
UInt32 one-based tick, UInt16 key code and UInt8 down flag. Keyboard-only bundles
continue to encode as version 1. Existing keyboard traces decode and re-encode
byte-for-byte.

Version 2 uses magic `AEGRPL02` and adds one-byte record kinds. The listed size
includes the UInt32 tick and kind byte:

| Kind | Record | Size | Remaining fields |
| --- | --- | ---: | --- |
| 0 | Key | 8 bytes | UInt16 key code, UInt8 down flag |
| 1 | Controller connection | 7 bytes | UInt8 device slot, UInt8 connected flag |
| 2 | Controller button | 9 bytes | UInt8 device slot, UInt16 button code, UInt8 down flag |
| 3 | Controller axis | 12 bytes | UInt8 device slot, UInt16 axis code, normalized Float32 |

All multibyte integers use big-endian encoding. Axis values store an IEEE-754
binary32 bit pattern in big-endian byte order.

The device slot is a caller-assigned trace-local value, not a hardware identity.
Axis values must be finite and in [-1, 1]. Focus changes, physical device
discovery and game bindings are outside this format. The largest V2 record is
12 bytes, making the encoded maximum 98,412 bytes; V1's maximum remains 57,452
bytes.

`Cursor.advance` sends the current tick's ordered records through the existing
`ActionInput.advance` API and advances empty ticks as well. Controller
connection records are necessary because `ActionInput` starts controller
slots disconnected. Create a new cursor and input state to replay. Consumers
must serialize cursor ownership and must not feed a partially decoded bundle.

Run the synthetic public-API smoke check with
`swift run -c debug aegis-demo --replay-input-check`. The focused
`ReplayInputBundleTests` also cover V1 keyboard compatibility, mixed same-tick
ordering, controller reduction, size limits and malformed-record rejection.

## Record and diagnose a session

Run the following from the repository root on macOS. Keep the same executable
and fixture resources throughout. Each command starts a new process.

```sh
swift build -c release
demo="$(swift build -c release --show-bin-path)/aegis-demo"
work="$(mktemp -d)"
"$demo" --replay-record "$work/headless"
"$demo" --replay-check "$work/headless"
"$demo" --replay-check "$work/headless" --change-state
```

The last command deliberately exits 2. Its JSON identifies the first changed
checkpoint at tick 3, subsystem `movement`, frame 2. This is the second step
within a catch-up frame. A match or successful recording exits 0. Invalid
input, incompatible recordings, I/O, capture or drain errors exit 1. Read the
single JSON object on stdout. A preview can report `unavailableDrawable`,
`zeroPresentationTime`, `invalidPresentationTime` or `presentationTimeout`.
None counts as a successful display. A failure before the window or renderer
is ready can report `capture`. Raw values and paths are excluded. Use a new
regular file and a private directory. The CLI refuses overwrite, symbolic links at the
input filename and missing filenames. Discard an incomplete output after a write
failure. No replay runs during normal game launch.

For the same five frames with Metal, use a distinct recording.

```sh
"$demo" --replay-record "$work/visual" --offscreen
"$demo" --replay-check "$work/visual" --offscreen
"$demo" --replay-check "$work/visual" --offscreen --change-image
"$demo" --replay-check "$work/visual" --preview
```

The camera change at tick 4, frame 3 must diverge with exit 2. Preview requires
an unlocked graphical session and uses a temporary nonactivating panel.
Each successful preview frame requires an ordered positive presentation
callback and a readback from the corresponding drawable. Offscreen runs
report zero presented frames. Only the 640 × 360 route target is read.
Each frame contributes four signed 64-bit words of its SHA-256 digest
(`visual.0` through `visual.3`, big endian). No screen content or raw image
files are retained. Compare exactly on the same renderer and device.
Headless runs omit rendering and require a headless recording.

The fixture binds the first 20 SHA-256 bytes of the executable and the
SHA-256 of the concatenated sector 0 and 1 file digests. It requires the
exact mixed input, seed, timing policy and checkpoint keys. It exercises
six 50 Hz ticks at 20, 200, 20, 20 and 20 ms. The 90 ms clamp and two-step
limit drop 110 ms and 40 ms respectively during the stall. The fixed fixture
does not load arbitrary game content.

## Attended replay pilot

For a short display diagnostic, use the visual recording above with an
unobstructed Mac desktop. This command opens a nonactivating panel. Freeze
a [session profile](presented-session.md) with `framesPerLap` set to 5 first.
Supply the 64 lowercase hexadecimal digits of the frozen candidate digest.
For a standalone lab check use the digest of the diagnostic profile as a
local identifier only. Keep that trace out of release dossiers.

```sh
mkdir -m 700 "$work/pilot"
/usr/bin/time -l "$demo" --replay-check "$work/visual" --preview \
    --pilot "$CANDIDATE_SHA256" "$work/pilot" 2>"$work/pilot/time.log"
```

The pilot prepares the six simulation ticks once. It repeatedly renders
the five reference frames, compares all 26 checkpoints each lap and
records raw presentation times until at least 15 seconds have elapsed
across two or more laps. It stops admitting draws after 40 seconds.
Serial GPU waits, readbacks and comparisons are part of this diagnostic.
It does not measure interactive game throughput.

Require exit 0, `mode: "pilot"`, `status: "matched"` and agreement between
`presentedFrames`, `pilot.frames` and five times `pilot.laps`. Use the
maximum resident set size in bytes from the time log as `RSS_BYTES`.

```sh
python3 Scripts/evaluate-presented-session.py "$PROFILE" "$work/pilot/trace.jsonl" \
    --seconds 15 --maximum-rss "$RSS_BYTES" --candidate-sha256 "$CANDIDATE_SHA256" --session 1
```

Exit 2 from the demo reports the first divergent checkpoint in the
failing lap. Exit 1 includes detected interruptions (`interrupted`) and
invalid trace configuration or destination (`sessionTrace`). Neither
failure publishes a trace. Leave prior output intact and retry in a fresh
private directory. A successful pilot cannot satisfy a release session.

## Public session API and limits

1. Construct a `ReplayTimeline` from a validated input bundle, fixed-step
   limits and elapsed microseconds per frame. Call `play(bindings:step:)`
   with freshly initialized simulation state. The callback receives the
   one-based tick, one-based frame and reduced action snapshot. Empty render
   advances consume a frame number. Multiple ticks may share a frame.
2. Collect scalar `ReplayStateCheckpoint` values in strictly increasing
   (tick, ASCII subsystem) order. Use only non-sensitive labels of 1–64
   letters, digits, periods, underscores or hyphens. Include the final tick.
   Encode with `ReplaySession(timeline:checkpoints:).encoded()`.
3. Bound the file read before decoding with the expected engine and asset IDs.
   Verify the consumer's required checkpoint coverage, bindings and fixture
   policy before playback. Replay with fresh state, then use `compare(actual:)`
   and encode its report with `JSONEncoder`. Missing, unexpected and changed
   observations are distinct. Invalid ordering and duplicate keys throw.

Session V1 stores `AEGSES01`, sorted-key Foundation JSON without escaped
slashes, and a 32-byte SHA-256 checksum over both. JSON embeds the original
input bytes as base64, the two limits, all elapsed times and resulting
cumulative ticks, clamp and step-limit omissions, and scalar checkpoints.
Decode recomputes the clock decisions and checks canonical encoding. This
experimental format assumes matching encoder and clock behavior. The
checksum detects damage and provides no authentication. Keep input and
checkpoint files private.

Limits are 2 MiB encoded, 4,096 frames, 10 seconds per elapsed sample,
a positive elapsed clamp at most one second, 1–64 steps per advance,
8,192 checkpoints per trace and the inner input limits above. The route
uses the existing 64 MiB residency ledger and serial readback. These
functional diagnostics do not establish sustained display cadence, a
portable image baseline, independent game qualification or full-engine
determinism. Track remaining production gates in [#91](https://github.com/mehul0810/aegis-engine/issues/91).
