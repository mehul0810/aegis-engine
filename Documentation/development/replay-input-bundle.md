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
8,192 checkpoints per trace and the inner input limits above. After checksum
verification, the JSON decoder checks both array counts before decoding
any frame or checkpoint elements. The outer byte limit still applies to
JSON parsing. The replay CLI reports a session bounds failure as
`reason: "bounds"` with exit status 1. The route
uses the existing 64 MiB residency ledger and serial readback. These
functional diagnostics do not establish sustained display cadence, a
portable image baseline, independent game qualification or full-engine
determinism. Track remaining production gates in [#91](https://github.com/mehul0810/aegis-engine/issues/91).

## Gameplay and image diagnostics

Use a private temporary directory and one build of `aegis-demo`. To run
headless, use only the first three commands and omit `--offscreen`.

```sh
"$demo" --replay-record "$work/game" --gameplay --offscreen
"$demo" --replay-check "$work/game" --gameplay --offscreen
"$demo" --replay-check "$work/game" --gameplay --offscreen --change-state
"$demo" --replay-check "$work/game" --gameplay --offscreen --change-image
"$demo" --replay-check "$work/game" --gameplay --offscreen --profile
```

The opt-in route launches the interaction lab box with a controller press at
tick 2 and releases it at tick 3. Both steps occur in frame 2. The recording
requires a pedestrian to hear the launch and walk while the box is in the
second sector. The 60 Hz route records 60 ticks in 59 frames. Each tick
stores the pedestrian's horizontal position and sense, box X, objective
flag, box Y/Z and resident sector ID under `ai`, `movement`, `objective`,
`physics` and `streaming`. The single-sector window admits the corresponding
mesh with a validated manifest and releases it on eviction or teardown.
The gameplay view uses the articulated lab pedestrian, the full box pose
and a beacon that changes from amber to green on completion. The synchronous
CPU window selects one active sector. The GPU table holds both small meshes
to keep capture timing independent of asset loading.

Add `--verify-visuals` to an offscreen gameplay check to compare the same
frame with one input changed. Require more than 100 changed pixels in the
expected half of the image for each control. Restore each frame exactly.
Hold box height at its initial value at tick 14 and X at tick 30. At tick
60 freeze the pedestrian, swap the active tile material in place and
reverse the beacon separately. For the beacon count green-to-amber pixels.
These controls operate on lab textures and do not read the desktop.

The combined report keeps its original ordering. For an image replay,
`state` and `image` report the first difference in each stream independently.
Each frame samples only its last accepted tick. A transient disagreement
can have a matching image. Alphabetical order breaks ties within a tick
and does not identify a root cause. Dropping the launch must first change
`ai` at tick 2 and change the image at tick 3, both in frame 2. The camera
control changes only the image at tick 4 in frame 3. Each control exits 2.
Use `--limit-capture` with an offscreen recording to exercise refusal after
one frame. Expect exit 1, no published output and a successful fresh retry.

### Paired capture budget

Freeze the same executable, assets and recorded route. Require exact state
and image equality, with four digest words per captured 640 × 360 frame.
Warm up one lap per mode. Then measure four pairs in alternating order
with identical scene submission and serial completion waits. The baseline
skips the blit, CPU copy and hashing. Both arms retain the same serial
readback allocation, charged at up to 1 MiB including alignment. Count every completed frame and
digest. Reject incomplete samples, nonpositive GPU intervals, any missing
image observation or a capture lap crossing the 40-second session deadline.
Check that deadline at frame boundaries. It cannot interrupt a blocked GPU
wait. In this fixed lab workload require no more than 1 MiB of Metal growth
from the first measured frame to the highest sample in each mode.
Retain the 64 MiB route ledger, one 921,600-byte readback at a time and at
most 59 frames per lap. Require a drained runtime and zero retained charges
before reporting. No relative speedup or throughput threshold is implied.

Use the same process for both modes. Report process CPU including digest work,
wall time, host submission time through commit and command-buffer GPU time
separately. Sample process physical footprint and Metal allocation at frame
completion. The counters overlap and can include earlier allocations.
This measures offscreen image capture cost for precomputed positions, excluding
simulation, setup and file I/O. It supplies no display or hardware-tier verdict.

## Separate driving preflight

Run `python3 -B Scripts/test-clean-room-replay.py` from the root. The script
builds the engine-owned clean-room example in a disposable package against
the exact local Git HEAD, checks its lock and hashes both candidate sources.
Its normal package and older dependency pin stay intact. Use a revision
containing the public replay APIs. Edits to Core outside HEAD are excluded.

The unchanged driving objective must complete in 417 steps with arrival at
208. Two recordings must match byte for byte. Each fresh process compares
1,668 ordered checkpoints. Missing the first throttle at tick 58 must first
change `vehicle` at frame 58. Malformed input must fail without echoing
payloads, followed by a matching replay and an unchanged normal drive.
Independent game qualification remains open.

## Reading a divergence

Exit 2 includes a `differences` summary. Start with `simultaneous`, which
lists every stream that first differed at the earliest tick. `changes`
orders the affected streams by first tick, then name. Each row gives
its first frame, first and last tick and number of changed ticks. Four
digest words count as one image. With images enabled, frame counts separate
state-only, image-only and shared differences. Headless runs leave these
three counters at zero.

`possibleContributors` lists upstream observations that still differ at the
first affected tick. The latched objective can also reflect earlier differences. Box motion selects the sector. Pedestrian
activity and sector membership drive the objective. The image depends on
all five gameplay signals. A camera change can also alter pixels without
a state difference. The observations alone cannot establish causation.
For a missed launch, inspect the shared controller input to the tied AI,
movement and physics observations before diagnosing the later sector and
objective differences. Raw values and paths stay out of the report.

## Repeated gameplay restart

Run the full check against an offscreen gameplay recording from this build.

```sh
"$demo" --replay-check "$work/game" --gameplay --offscreen --soak
```

The same process reads the session once and creates a new input cursor,
simulation, sector window, renderer, runtime and readback for each pass.
One Metal command queue serves the rig and renderer across drained passes.
The Metal baseline includes that queue. Recreating queues on every pass
exceeded the allocation limit by lap four on the M1 Max.
After one warmup, require 180 exact replays of 60 ticks and 59 images each,
paced to one lap per second. After lap 90, an extra capture must refuse
its second frame, drain and allow the next complete lap to match. Require
182 drained capture sessions including warmup and refusal. Stop on the
first divergence with exit 2 and omit the success summary. A different
capture failure or a drain failure must exit 1.

Sample resident bytes and Metal allocations separately after teardown.
Cap growth above the warm baseline at 32 MiB and 4 MiB respectively. The
limits cover sampled retention between sessions. They do not measure
in-frame peaks. Check a 240-second deadline between cycles and retain the
per-capture deadline. Use an external 300-second process timeout for a
blocked driver call. The `--soak-short` regression runs six unpaced laps
with refusal after the third, under a 30-second cycle deadline. Neither
test establishes sustained interactive frame rate or physical presentation.
