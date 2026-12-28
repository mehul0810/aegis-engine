# Physical Mac frame-ledger producer

The v1 bundle report consumes rendered-frame and presentation CSV files. This
producer joins a recorder's bounded JSON Lines event stream into those files
without relying on callback arrival order. It does not open a window, collect
Metal or display callbacks, read pixels, sample resources, authenticate a host,
or qualify a performance target. A route-specific host must supply the events.

Run the executable entry point with an event stream and a new output path:

```sh
python3 Scripts/produce-physical-mac-frame-ledger.py \
  /path/to/capture-events.jsonl /path/to/run-01/frame-ledger
```

The producer refuses an existing output path. It writes
`rendered-frames.csv` and `presentations.csv` using the headers consumed by
`report-physical-mac-captures.py`, a `route-frame-identities.csv` sidecar,
and `producer-evidence.json`. Route-frame IDs are represented in output only
by SHA-256 digests. The input stream's digest and the hardware, source/build,
route, and workload digests are retained in the sidecar.

## Event contract

The first JSONL line is a version-1 header. It declares
`evidenceScope` (`synthetic` or `physical`), `hostProfile`, source commit,
build ID, binary digest and toolchain, hardware-report digest, route digest,
workload digest, target mode and dimensions, and the fixed 60-second warm-up
plus 180-second measurement protocol. The legacy v1 physical profiles describe
native 3840×2160 at 60 FPS for `m1_max_32gb`, or reconstructed 3840×2160 at
30 FPS from a smaller internal size for `base_m1_8gb`. The diagnostic physical
`current_device` host profile uses fixed native output with equal internal and
output dimensions, width 1–3840, height 1–2160, and 30, 60 or 120 FPS.
Its hardware and display facts must cover that target and match the bundle.
A frozen `current_device` qualification additionally binds the profile to the
diagnostic hardware scope digest and retains the same capture and review gates.
The synthetic profile accepts fixture dimensions but can never qualify hardware
performance.

The header declares four separate clock domains. Route elapsed and presentation
timestamps use host-monotonic seconds from route start, as required by the v1
report. CPU start/end values are durations from the host CPU timing source.
GPU start/end values are Metal command-buffer GPU timestamps. The producer
subtracts each CPU or GPU pair within its own domain; it does not compare CPU
timestamps to GPU timestamps or infer presentation time from callback arrival.
These declarations are producer input and are not authenticated by this tool.

Each measured-window `render` event has a contiguous capture-local frame ID,
an opaque route-frame ID, a unique presentation token, route elapsed seconds,
CPU timing pair, available GPU timing pair, actual internal/output and drawable
dimensions, and decoded-pixel digests. Each `repeat` event associates a new
display request with an already rendered frame and route-frame ID without
adding a new render row, and carries the dimensions of that actual drawable.
Each `presented` event carries a callback ID, presentation token,
callback observation index, and actual presentation timestamp. Tokens join
requests to callbacks; frame IDs join callbacks to newly rendered output.
Multiple presentation rows can reference one frame ID, which is how repeated
frame content remains distinct from new renders. In ledger mode, the bundle
reporter checks that every rendered frame in a complete ledger appears in the
presentation rows. Extra repeats cannot fill the gap for an unpresented render
even when the totals agree. These frame-attached pixel digests belong to the
fixed-mode v1 format.

For fixed mode, `recordFixedPixelPair` can fill both empty digest fields after
commit and GPU completion. Each readback carries its original capture, frame,
route ID and dimensions. A missing pair leaves the row incomplete and a crossed
or duplicate pair invalidates the capture. The offscreen test
`testScheduledResolveBindsBothMetalReadbacksToTheSubmittedFrame` reads the
generic scene graph's separate RGBA8 color and 1:1 resolve textures on two
changing frames. It checks both hashes against the serialized rows and emits
no presentation callbacks. This does not wire readback into the native
SectorRoute window or validate reconstruction.

The final JSONL event must be a terminal summary of accepted submissions,
rendered frames, presentation requests, callbacks received, excluded
submissions, invalid timestamps and pairs, segment breaks, and offscreen sample
count. The producer reconciles the submission, render, request, and callback
totals against the event rows. Any non-zero exclusion, invalid pair or
timestamp, or segment break makes the evidence incomplete; a missing summary
or truncated stream is rejected before output is published.

The producer records `offscreenSamples` but does not emit offscreen timing rows.
When the count is zero, ledger-mode reports keep `samples.offscreen` at zero and
emit null offscreen timing distributions with `offscreenTimingAvailable: false`;
this is missing optional diagnostic data, not performance evidence. When the
count is positive, the route-owned capture wrapper must provide a root-level
`offscreen.csv`, and its row count must match both `run.json` and the producer
sidecar. Legacy pre-ledger bundles continue to require offscreen sample rows.

Callbacks are sorted by their presentation timestamps when writing the report
CSV. Receipt-order reversals are counted in the sidecar. Missing callbacks,
duplicate callback IDs or tokens, unknown references, absent GPU timing,
missing pixel digests, mismatched frame or drawable dimensions, backward
presented-frame IDs, invalid frame ordering, and
incomplete window coverage make `captureEvidenceComplete` false and return
exit code 2. The diagnostic CSVs and sidecar remain available for inspection.
The report's own evidence gate still runs afterward and rejects any missing
bundle evidence.

## Adaptive reconstructed M1 Max v2 contract

This additive contract is recorded in [ADR 0142](../adr/0142-adaptive-physical-capture-ledger.md).

Schema v2 is additive. Keep run manifests at schema v1 and preserve their
fixed-mode meaning. An adaptive M1 Max run is allowed only with a v2 frame
ledger, a declared reconstruction method, 60 FPS, and fixed 3840×2160 output.
`capture.internalWidth` and `capture.internalHeight` describe the initial tier;
each fresh render row then records its actual internal tier and dimensions.
The frozen tier set is `balanced_1920x1080` (1920×1080, rank 0) and
`quality_2560x1440` (2560×1440, rank 1). A run starts at a declared tier and may
move only one rank at a time, with an explicit `initial`,
`reduceInternalResolution`, or `restoreInternalResolution` reason. The fixed
switch bounds are five seconds of minimum dwell and at most 36 transitions in
the 180-second measured window. These are capture-contract bounds, not quality
or performance thresholds.

For every fresh rendered frame, v2 validates the declared tier, internal
dimensions, 4K output and drawable dimensions, output mode, reconstruction
method, and transition reason. The producer rejects undeclared sizes and
changes to the frozen output or reconstruction declaration. The report lists
per-tier render counts, distinct presented-frame counts, CPU/GPU timing
distributions, presentation-FPS contributions, and visual-sample counts. The
qualification cadence gate counts distinct rendered frame IDs that were
actually presented over the exact 180-second measurement interval. Callback
interval cadence remains diagnostic, so repeated presentations cannot satisfy
the fresh-frame rate.

V2 visual sampling is a separate sparse event stream. A `visualSample` is
bound to the capture ID, frame ID, route-frame digest, presentation token,
internal tier and dimensions, fixed output dimensions, render mode, and
reconstruction method. The sample time must follow GPU completion and fall
within the bounded five-second drain. There can be at most two samples, one
for each declared tier that presented a fresh frame. The host supplies the
paired decoded-pixel digests and PNG artifacts; the collector stores digests
only. It does not read a framebuffer-only drawable, block presentation, or
hash every frame. The reviewer sidecar and reporter bind the human decision
and pixel digest to each sampled frame. A missing, late, duplicate, dropped,
wrong-capture, wrong-frame, or wrong-extent sample keeps the run incomplete or
invalid; a timing-only bundle cannot pass adaptive qualification.

The profile IDs `m1_max_32gb_adaptive_4k60` and
`m1_max_32gb_8gib_game_footprint` both describe an M1 Max 32 GB host. The
second applies the owner-set 8 GiB ceiling only to the measured game-process
physical footprint; it is not an 8 GB-device profile. The base M1 8 GB device
remains its own reconstructed 4K/30 host profile. No performance or visual
budget is supplied by the fixture or this contract; each physical profile must
retain previously accepted thresholds and be frozen before its acceptance
runs.

Input is capped at 64 MiB, 4 KiB per JSONL line, 16 levels of JSON nesting, and
200,000 events. Each output CSV is capped at 16 MiB and the producer limits
rendered frames and presentation requests to 50,000 rows, which covers the
existing 180-second capture window at well above the 60 FPS target. The output
sidecar always says `performanceTargets: unverified`; no quality floor,
failure threshold, or performance verdict is defined here.

## Native collector foundation

`Sources/Platform/NativeFrameDiagnosticCollector.swift` provides an opt-in
bounded recorder core for a route-owned host to integrate later. It assigns
capture-local frame identities and presentation tokens, accepts GPU timings
only through an explicit GPU-completion call, and accepts presentation rows
only through an explicit call made with an actual presented timestamp. A repeat
gets a new presentation token while retaining the original rendered-frame ID.
The collector keeps CPU, GPU, route-elapsed, and presentation clocks separate.
A callback timestamp earlier than its own token's request is rejected as an
invalid pair. Receipt order may still differ from presentation order.

Record methods use a try-lock, keep at most 50,000 presentation requests and
callbacks, and do no serialization or file I/O. The serialized stream is capped
at the ledger's 64 MiB input limit. `finish()` closes event admission, waits off
the render path for calls already admitted to complete their accounting, then
freezes the report and serializes fixed-mode v1 or adaptive v2 JSONL. Record
calls never wait for this finalization or for file I/O. Later calls are rejected and counted separately
as `postCutoffRejections`; they cannot change the frozen report. Since the v1
ledger has no generic dropped-event field, the adapter sets its
`excludedSubmissions` completeness marker when any admitted event is lost,
while the returned report retains the exact loss counts. Missing GPU data,
callbacks, or required visual samples remain missing and make the collector
report incomplete. In v2, full-rate `render` rows deliberately contain no pixel
digests. The separate `recordPixelSample` call accepts only bounded digests,
requires their dimensions and frame/token identity to match a presented fresh
frame, and validates the sample timestamp against the GPU-completion timestamp.
The pixel callback may arrive before the completion callback; the final join
checks the timestamps after all events have drained. No drawable readback,
blocking presentation, or hashing runs inside this collector.

The collector and event sidecar retain `evidenceScope`, but structural
completeness is not proof of physical provenance or a performance pass. When a
run manifest sets `frameLedgerPath`, the physical bundle reporter consumes the
producer sidecar and checks its identities, counts, output digests, and route
frame joins against those files. A physical profile requires a sidecar with
physical scope for each run and rejects explicitly virtual or synthetic host
models. These checks bind content and declarations. Independent verification
of the host, event source, and display presentation remains separate.
Synthetic ledger output and legacy manifests without `frameLedgerPath` can
still produce diagnostic reports. Physical sampling and reviewed adaptive runs
remain separate qualification gates.

## Current integration boundary

The committed synthetic fixture validates the offline executable path,
including shuffled callback receipt, repeated frame references, missing
callbacks, duplicate callbacks, unavailable GPU timing, and target identity.
`NativeFrameDiagnosticMetalBridge` is an opt-in adapter for route-owned frame
receipts. `NativePresentationCapture.observe` can register both a frame's
command-buffer completion and drawable presentation callbacks: GPU start/end
come from a completed `MTLCommandBuffer`; presentation time comes only from
`MTLDrawable.addPresentedHandler` and `presentedTime`. The route supplies the
frame receipt and monotonic host-time origin. A zero presented time returns a
not-presented-or-dropped outcome and remains missing in the ledger; invalid
times are rejected and counted. The ordinary rendering path creates no bridge
and does no additional timing work.

`AegisPlatform.NativeFrameDiagnosticCaptureSession` is the experimental
host-owned handoff for a controlled consumer. Its initializer requires explicit
evidence scope, host profile, source/build identity, hardware-report digest,
route and workload digests, target settings, and the route-start host timestamp.
For each fresh render, the route supplies its frame identity, host and CPU
times, internal/output/drawable dimensions, and decoded-pixel digests when
those have actually been measured. A repeated presentation reuses an accepted
render receipt and receives its own presentation token. `observe` registers
the existing Metal bridge on the command buffer and drawable; GPU and actual
presentation callbacks remain separate. By default the session does not read back or
hash pixels, sample thermal or memory state, own the game loop, or verify that
the supplied host, route, or asset rights are genuine. Its default maximum is
50,000 requests. The route owner must mark pauses and interruptions with
`recordSegmentBreak()`; v1 treats any such break as incomplete. The report
remains diagnostic until the offline producer and physical-bundle evaluator
accept all required evidence.

The module-internal `admitFreshFrame` can reserve a receipt before commit.
The caller registers callbacks with that receipt and calls `resolveFreshFrame`
with the measured CPU end time after commit, or reports an abort. GPU and
presentation callbacks can join the reserved slot before that timing arrives.
Each reservation settles once. An aborted or unresolved reservation counts as
a dropped submission and withholds JSONL. The v1 and v2 formats require
measured CPU end times and contiguous frame IDs. A committed frame whose
drawable was dropped still has a render row and a missing presentation.

`finish()` closes admission and allows at most 250 ms for already-admitted
record and handler-registration calls to leave. If it returns `timedOut`, it
emits no report and keeps the session closed; call it again after those calls
complete. The admission lock is not held while Metal handlers are installed or
callbacks run. Asynchronous GPU or presentation outcomes that have not reached
the collector when finalization succeeds remain missing.

The native capture owner can use the internal `finishAfterCallbacks` after
stopping frame submissions. It closes input and handler registration, then
waits off the main actor for registered GPU and drawable outcomes to reach the
recorder. The caller supplies a monotonic deadline. On timeout the method
returns no report, keeps input closed and allows another drain attempt. A
dropped drawable settles its callback without providing a presentation row.
Check `captureEvidenceComplete` before using a finalized report as complete
evidence.

The engine-owned [`SectorRoute`](../../Samples/NativeWindow/SectorRoute.swift)
uses a short, fixed-time input sequence in `aegis-demo --streamed-sector-route
--window-smoke`. Its replay step accompanies the explicit snapshot to the
`.scene` submission and into the existing drawable probe. The probe requires three distinct steps with ordered, positive drawable
presentation times. Each step needs a completed GPU interval from the same
command ending by presentation. Either callback may arrive first. The
streamed probe checks the actual drawable extent, visible window, display ID,
mode, refresh and backing scale at submission and checks the window binding
when handling the callbacks. Losing that binding invalidates the run.
The accessory window remains behind other apps. AppKit visibility allows
partial occlusion. These samples establish neither changed pixels nor sustained
cadence. A hidden preflight cannot satisfy this check. Rejected
and exhausted inputs carry no identity. Headless tests exercise the snapshot
handoff and the probe's identity rules with synthetic callbacks.

The package replay configuration can accept a caller-owned capture session.
For a tagged `.scene` submission in the session's measured window,
[`NativeStreetApp`](../../Sources/Platform/NativeStreetApp.swift) reserves its
receipt, registers the command and drawable callbacks, and measures CPU end
immediately after commit. Capture registration failure aborts the receipt
while the render still commits. The short CLI probe uses its presentation
counter and stops after three presentations or a five-second timeout. The
probe refuses scenes configured with a full capture session before opening a
window. The native sample host's internal `finishReplayCaptureAtRouteEnd`
waits until the session's monotonic route clock reaches 240 seconds. An early
wake leaves frame admission open. At route end it closes admission and pauses
the view, retains the renderer and window through the callback drain, then
releases the host resources. Completion requires the finalized report's
evidence to be complete. The sample's `SectorRoute.captureStreamedReplay`
derives the input sequence from the bundled streamed sector fixture and checks
the 60 FPS target and route SHA-256 before preparing the scene or opening a
window. It passes the validated inputs and capture metadata to
`NativeStreetApp.captureReplayWindow`.
Before an attended run, use
`aegis-demo --streamed-sector-replay-preflight` to exercise the same window
placement at native 1920 × 1080 and 60 Hz. It checks the active display,
backing pixels, requested cadence and MetalKit drawable size while the
window stays hidden and paused. It requests no drawable and reports zero
presented frames. The output is a geometry check only. Keep the physical
capture protocol and its hardware report separate.

### Attended streamed-sector diagnostic

Use a clean checkout and its own release build. Source revision and toolchain
are caller declarations. The recorder hashes the running binary and bundled
sector packs. Both modes require a new output directory in a trusted private
parent. Preparation checks the hidden window and writes inputs only.

```sh
swift build -c release -j 2
demo=.build/release/aegis-demo
root=$(mktemp -d)
revision=$(git rev-parse HEAD)
toolchain=$(swift --version | head -n 1)
"$demo" --streamed-sector-replay-capture "$revision" "$toolchain" "$root/prepared" --prepare
python3 Scripts/report-physical-mac-captures.py --preflight-current-device "$root/prepared/hardware-report.json" 1920 1080 60
```

When ready to give the app focus for four minutes, keep the window fully
visible. Use a separate process with an outer timeout to bound a stalled
window loop. Escape or Command-W interrupts the run.

```sh
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:], check=True, timeout=270)' \
  "$demo" --streamed-sector-replay-capture "$revision" "$toolchain" "$root/run" --attended
```

Each invocation writes its own plan.json, hardware-report.json, route.json
and canonical settings.json. The native run checks the display identity and
mode at launch and requests every measured SDR digest and resource sampling.
It checks each scripted action and reset after simulation. Missing an objective
or reset breaks the ledger even if held frames present. Closeout allows five
seconds for draining. Inspect the exit status and diagnostics together.
A nonzero exit can leave only the inputs or a partial diagnostic record.
The first interruption is retained through teardown. The CLI distinguishes
a changed display binding, full occlusion, a closed window, a quit request,
unavailable closeout, a drain timeout, a finalization conflict and a window
loop that ended without a result. An outer process timeout is separate.
A finalized ledger is saved under `capture/capture-events.jsonl` when available.
Pass it to the producer above with a fresh destination. Never combine inputs
from separate invocations.

The attended recorder build `streamed-sector-native-sdr-readback-v2` saves
`capture/route-start.json` alongside the event stream on finalization, even
when the diagnostic is incomplete. This does not change the v1 ledger schema.
The sidecar records schema version 1, `capturedAtUTC` and `inputSha256` of the
original JSONL bytes. Use this time for the start of warm-up. The schedule
uses the midpoint of two monotonic readings around a single system clock
read. A reversed interval or one wider than 1 ms stops startup. This limits
sampling uncertainty but cannot verify system clock accuracy. Preparation
and offline replay checks provide no attended start time.

The recorder selects the first measured objective action before launch.
The bundled trace puts it at measured frame 180, route step 3780.
Both IDs enter the settings digest. The hash worker copies the selected
RGBA8 rows before releasing that slot, without Metal row padding. This
retains one extra 8,294,400-byte image at 1920 × 1080 (at most 33,177,600
bytes at the supported ceiling), separate from staging and PNG encoder
memory. Closeout encodes the image only after CPU and GPU records join.
A missing sample, wrong identity, digest mismatch or expired encoding
deadline leaves the requested capture incomplete.

Direct SDR uses a single surface. The two PNG files therefore contain the
same image. For this trace, point the run manifest's `pixelEvidence` at
frame 180 and the following paths relative to the run root.

- `capture/pixels/visual-samples/fixed-180.internal.png`
- `capture/pixels/visual-samples/fixed-180.output.png`

Review the decoded pixels against the matching ledger row before evaluating
visual quality. An image can survive other failures. Its presence alone
does not establish presentation, interactive latency or a three-run result.

For an offscreen check of the same selection and export code, use a new
destination under an existing private directory. Use letters, digits, hyphens
or underscores for the final directory name, at most 128 bytes.

```sh
"$demo" --streamed-sector-replay-check "$revision" "$toolchain" --sample "$root/sample" > "$root/check.json"
```

This separate 128 × 128 synthetic workload writes the event stream and
pixel files directly under the sample directory. It produces no presentation
callbacks and must report incomplete capture evidence. The normal serial
and paced checks do not request a PNG.

Full replay windows derive their content size in points from the requested
native pixels and screen scale. The direct SDR path rejects reconstructed
targets and mismatched cadences. The borderless window accepts Escape
or Command-W to cancel. A changed display binding or full occlusion
interrupts capture. Inspect for partial obstruction separately. Ordinary interactive windows and the
short probe retain their original size.

The capture entry point creates the capture clock and session, owns the window loop,
and returns the route-end closeout. Closing the window or requesting quit
before closeout interrupts the run and returns incomplete evidence. A late
closeout cannot replace that result. Interruption can return without
a finalized report. A segment break during a completed run keeps the
evidence incomplete even if all presentation callbacks arrive.
During the measured window, a MetalKit drawable-size notification that differs
from the declared output in pixels also records a segment break. This covers
backing-scale changes that alter the pixel extent, even when the drawable
returns to its target size before the next submission. Same-size notifications
and setup changes during warm-up do not break the capture.

The package sample can pass `observingDirectSDRFrame: 7201` to
`SectorRoute.captureStreamedReplay` to request one measured step by its
one-based route ID. Only the two opt-in pixel modes require a readable drawable. Direct SDR
renders straight into the output, so one BGRA8 copy supplies both v1 digests.
This is one surface observation. Separate internal and reconstructed outputs
require a different producer. The copy uses at most one 3840×2160 staging
buffer and affects the observed workload. The process footprint, device
allocation and thermal reading include the staging allocation and are sampled
before commit. At closeout the observer requires the matching committed frame,
successful GPU timing and a sample timestamp within CPU submission. It hashes
decoded RGBA8 rows without padding and returns the frame and route IDs plus the
reading in `Report.frameResources`. Missing, crossed, duplicate or stale
observations withhold the pair and leave the report incomplete. The offscreen
test exercises the GPU handoff without a drawable presentation callback.
One observation cannot fill every v1 row or the resource time series.

For a fixed direct SDR run, pass `captureAllDirectSDRFrames: true` instead of
selecting one step. The session requests a copy for **every admitted fresh
submission** in the measured window. It uses up to three reusable staging
buffers, matching the native submission limit. Each buffer holds one BGRA8
surface with a 256-byte aligned stride. The maximum combined staging size is
99,532,800 bytes at 3840×2160. This excludes driver overhead and ledger
metadata. The session retains at most one digest per admitted frame under
the existing 50,000-request ceiling.

Each slot stays occupied through GPU completion and hashing on a serial
worker. If all three are busy the frame still renders, its digests remain
missing and the window fails. Closeout uses the existing deadline and joins
each result to its capture, frame and route IDs after CPU and GPU settlement.
`Report.pixelWindow` records requested and attached counts, peak slots in
use, staging size, capacity misses and unfinished work. The session releases
its staging references at closeout. An outstanding command or hash can keep
its buffer alive until it finishes. Readback changes the measured workload.

The headless test advances 14,400 scripted ticks and checks one serial
128×128 Metal readback per measured route second against a separate copy
(180 frames). The route clock is synthetic. This leaves the full-rate live
run and drawable presentation gates open.

For sustained resource evidence, pass `samplingReplayResources: true` to
`SectorRoute.captureStreamedReplay`. This option works independently of the
pixel observer and leaves drawable access unchanged. It takes a reading on
the first admitted submission in each whole second of the measured route
(at most 181 readings including the end boundary). If both observers select
the same frame, they share the reading. The sample time is the actual
host-clock reading after querying the counters. Missed seconds are never
backfilled. Sampling can miss shorter peaks.

After closeout, `Report.resourceWindow.rows` retains the valid readings with
their original frame and route IDs. `Report.resourceWindow.csv` supplies the
existing `resource-samples.csv` bytes only when the window is covered. Each
sample must fall inside its committed CPU interval with GPU timing recorded.
Process footprint and Metal allocation are separate counters. Zero Metal
bytes is valid. A missing process reading, stale or crossed identity, or
unsettled submission blocks export. The first and last readings must be within
one second of the endpoints, with no gap over two seconds. The resource check
cannot satisfy missing pixel or presentation requirements.

### Combined offscreen replay check

On a Metal host, run the opt-in check from a clean checkout with its matching
release build. It uses the bundled sector packs and opens no window.

```sh
swift build -c release --product aegis-demo
python3 Scripts/test-demo-arguments.py "$(swift build -c release --show-bin-path)/aegis-demo" \
  --full-replay DemoArgumentsTest.test_combined_streamed_sector_replay
```

The check advances the 3,600 warm-up inputs without rendering, then submits
all 10,800 measured inputs at 128×128 in trace order. It settles asynchronous
loads at sector transitions and waits for each GPU completion and digest
before the next submission. The v1 clock starts at the 60-second offset
after input warm-up. CPU intervals, resource readings and elapsed time use
the unscaled host clock from that point. The nominal 180 seconds of inputs
can finish in much less wall time. The check reports actual frame and
resource coverage separately. It cannot establish sustained 60 Hz.

The script passes checkout HEAD and the toolchain to the release CLI,
checks the executable and route hashes, then joins the returned v1 render
rows to the first admitted frame in each observed host second. It verifies
both pixel hashes, checks 39 return cycles and rejects a crossed resource
identity. Raw diagnostics stay local. No drawable callbacks are supplied,
so the synthetic capture must remain incomplete.

To pace the measured interval on the same release build, use this separate
opt-in. The wrapper passes `--paced` to the demo and limits the process to
205 seconds.

```sh
python3 Scripts/test-demo-arguments.py "$(swift build -c release --show-bin-path)/aegis-demo" \
  --paced-replay DemoArgumentsTest.test_combined_streamed_sector_replay
```

Warm-up still advances 3,600 inputs without rendering or pacing. From the
measured host start, zero-based tick `i` waits until `i / 60` seconds and has
a deadline of `(i + 1) / 60` seconds. A late tick keeps its identity and the
following deadlines stay fixed. No new tick starts once the window expires.
The clock runs through the last tick's interval. The script checks both the
external duration and actual frame and resource coverage, and requires all
10,800 rows. It counts starts at or beyond the deadline, CPU commit returns
after it, and host observations of completed readback and hashing after it.
These counts overlap. They describe this serial diagnostic only. Sampling
gaps use real reading timestamps, while empty seconds count whole measured
seconds without an admission. No deadline count implies a presentation.

Use the explicit local commands above for accelerated and paced replay.
They have distinct workload digests. Neither runs automatically on push.
The 205-second paced deadline still applies. A skipped run supplies no
pacing result.

### Fixed-step route and draw diagnostics

Run `aegis-demo --streamed-sector-replay-trace > route.json` to write the
existing v1 route format without opening a window. Hash those exact bytes
with `shasum -a 256 route.json`. The same command with
`--expect-sha256 SHA256` checks the declared digest before emitting any bytes.
The fixture schedules 3,600 warm-up steps and 10,800 measured steps at a
nominal 60 Hz, with whole out-and-back cycles in each period. The host
consumes one step per draw. For a full-length replay, the native closeout
reports how many steps were consumed and the peak lead and lag at measured
draw starts. The reference assigns step 1 to route time zero and caps the
expected step at the last planned input. The diagnostic counts draws that
did not submit a tagged frame separately from submitted presentation requests
without a recorded callback. Lead and lag remain advisory. A full fixed-schedule replay requires one
input per nominal tick and each measured step in order with a tagged
submission. The route ID at admission must also match the measured frame
index even when submission crosses the warmup boundary. An unfinished schedule or missing tag records a segment break
before drain. Closeout also checks the number of committed frames against
the planned measured count. A complete callback ledger alone cannot
establish that the scripted route finished.
An irregular synthetic draw schedule exercises both lead and lag. The
shadow comparison uses the same 60 Hz input trace for all policies, including
an action, reset, and second action during the stall. One draw repeats a
nominal tick, five nominal draw slots are then missed, and regular draws
resume. Both candidates process due inputs in order. All three policies
match the fixed-tick snapshots through the steps they consume.

| Shadow policy | Total updates | Peak updates per draw | Draws with pending steps after using the full budget | Post-stall draws through recovery | Final pending steps |
| --- | ---: | ---: | ---: | ---: | ---: |
| Current one-step replay | 11 | 1 | 7 | Still behind at the end | 4 |
| Due steps, cap of two | 15 | 2 | 4 | 5 | 0 |
| Due steps, cap of four | 15 | 4 | 1 | 2 | 0 |

Under a regular draw schedule, each policy uses one update per draw with no
pending steps. Use the cap of two as the first candidate for a later timed
trial because it halves peak update calls relative to four. The cap of four
recovers three draws sooner in this fixture.

A separate 30-second synthetic replay window compares one-step and cap-two
across three paired repeats with alternating execution order. Both policies
miss the same 12 of 1,800 nominal draw slots. One-step consumes 1,788 inputs
and ends 12 steps behind. Cap-two consumes all 1,800 inputs and recovers on
the twelfth returning draw. One-step exhausts its update budget with work
pending on 888 draws, compared with 11 for cap-two. Every replay matches
the fixed-tick snapshots through the inputs it consumes, including the
action–reset–action sequences. The test records zero presentations.

These are repeatable reducer invocation counts from the headless XCTest.
Timing the same loop would include XCTest assertions and snapshot collection
on a shared virtual runner. The next timing step is to measure the existing
streamed scene's update path in isolation with the same stall schedule and
separate counts for submissions and presentations. A live capture also needs
observed wall-clock alignment, bound source and hardware metadata, and genuine
pixel and resource samples.
[`PresentationResourceSamples`](../../Sources/Platform/PresentationResourceSamples.swift)
gathers process footprint, Metal allocation, and thermal aggregates.
The streamed-sector offscreen report binds completed readbacks to scripted
input steps using the ledger's `routeFrameId` field. It also records installed
mesh handles and logical charge at those steps, plus process and device
readings after its renderer and mesh stream have been released. The native
capture still needs a live run with sustained pixel readback, the resource
series and drawable callbacks enabled together. The
[headless scene consumer](../../Examples/SceneDocumentConsumer/README.md)
exercises the offscreen timing, RGBA8 digest, and device allocation inputs.
It emits a synthetic diagnostic receipt with no presentation callbacks.

No current public route provides the complete rights-cleared route/workload
inputs, source/build identity, captured hardware report, paired internal and
output pixel digests, and sustained Metal callback stream together. The
consumer must provide and preserve those values, then run three warmed captures
on each target Mac. Native per-frame pixel readback, resource and thermal
sampling, actual display-mode capture, private route replay, physical captures
on either Mac, and the three-run report remain separate gates. No physical
4K/60, reconstructed 4K/30, quality-floor, or failure-threshold result is
established by this adapter or its synthetic tests.

### Timing diagnostics in the adaptive snapshot host

Create one `NativeAdaptiveScene` with the `reconstructed4K` profile per
view and route. Before warmup, call
`beginReconstructedCapture(metadata:routeStartHostTime:maximumRequests:)`
on those controls. Retain the returned session. Pass the same controls to
`NativeSceneSnapshotApp.runReportingStartupFailure`. Use the actual
`CACurrentMediaTime()` at route start, exact source and workload identities,
and the physical M1 Max 32 GB profile only on that hardware. Metadata is a
caller declaration. The session cannot authenticate the device. Declare
the first **measured** internal size in the target. The 60-second warmup
can change the starting tier. Use 60 FPS and reconstructed 3840×2160
output. The method recorded by this path is `metalfx-spatial`.

Supply the route's stable frame ID in each snapshot. The host timestamps
CPU work from draw entry through submit and associates the actual
resolution decision with its GPU completion and drawable token. From
seconds 60 through 240 a fallback, undeclared first tier, invalid dwell
or mismatched drawable invalidates evidence. A transient drawable resize
counts as a segment break even when the next frame has the expected size.
Record other interruptions using the session's `recordSegmentBreak()`.

After the measurement window, await `finishReconstructedCapture()` on the
controls. A nil result with a session attached means the five-second drain
timed out. Preserve the timeout and call `finish()` on the retained session
for diagnostic closeout. Inspect the finalized report and pass its
`ledgerJSONL` to the existing producer. The original overload collects timing
only and leaves `missingVisualSamples` for presented tiers.

### Adaptive resource measurements

Pass `captureResources: true` with an explicit `captureVisualSamples`
choice to `beginReconstructedCapture`. Existing overloads leave resource
sampling off. The host reuses the replay resource sampler on the first
admitted draw in each whole route second, after optional image staging
and before commit. Sampling and staging costs remain in CPU timing.
The bounds are 181 readings including the exact end boundary, one second
of endpoint tolerance and a maximum gap of two seconds. A switch between
internal tiers does not reset this clock. A stall produces no backfill.

The report's `resourceWindowCovered` is nil when disabled and false for
incomplete coverage. `resourceSampleCount` counts validated readings.
Each must match a committed frame with GPU timing and fall inside that
frame's CPU interval. For a covered window, `writeCapture` exports
`resource-samples.csv` and `resource-binding.json` together. It withholds
both files for an incomplete window. Keep physical process footprint and Metal allocations
separate. These counters can overlap and sampling can miss brief peaks.
Resource coverage is independent of visual and presentation evidence.

The binding has schema version 1. Its `inputSha256` covers the exact
`capture-events.jsonl` bytes and `resourceSamplesSha256` covers the CSV
including its header and line endings. Its `frames` array has one entry per
CSV data row in order. Each entry contains the rendered `frameId` and
`routeFrameIdSha256` computed from the same UTF-8 route identifier as the
ledger producer. The exporter computes these digests after closeout.
Keep these files together and preserve the original bytes. This consistency
check cannot authenticate a host or establish the accuracy of its counters.

### Sparse image pairs for adaptive snapshots

Pass `captureVisualSamples: true` to the overload above and finish with
`await controls.finishReconstructedCapture()`. Allow staging headroom in
the shared ledger for one pair per tier. Each pair reserves four bytes per
internal and output pixel plus 2 MiB of driver headroom. The first admitted
frame of each measured tier gets one attempt. A denial leaves rendering
active and the evidence incomplete. The two additional SDR resolves
contribute to CPU and GPU measurements and can affect feedback. Include
sampling in the frozen workload.

After callback drain the utility queue reads only completed pairs whose
exact fresh token was presented. The session uses the earlier of the
caller deadline and route second 245 as its evidence cutoff. It checks
before each readback and around encoding. An ImageIO call already in
progress may finish later. Late pairs are discarded. A synchronous
`finish()` skips image export.

The capture exporter writes each entry in `report.visualSamples` unchanged
under `pixels/visual-samples/` as `<id>.internal.png` and `<id>.output.png`.
The caller owns the returned data and must budget for PNG retention
and temporary CPU encoding memory separately from GPU staging. The
ledger carries decoded RGBA8 hashes. The images are SDR tone-map
resolves of the HDR input and MetalFX output on the same command.
They exclude overlays and display processing. Verify the actual drawable
callbacks, bundle and independent visual review separately.

### Export a finalized report

Call `writeCapture` off the frame loop with an existing private directory
owned exclusively by the caller. Use a trusted path without a final
symlink. Choose a new run name of 1 to 128 ASCII letters, digits, hyphens
or underscores. For example, given a finalized report and a private
`captures` directory URL, run

```swift
try report.writeCapture(in: captures, runName: "run-01")
```

From the engine checkout, pass the exported stream to the ledger producer.

```sh
python3 Scripts/produce-physical-mac-frame-ledger.py \
  "$CAPTURES/run-01/capture-events.jsonl" "$CAPTURES/run-01/frame-ledger"
```

Here `CAPTURES` points to the same directory as `captures`. The exporter
stages the original JSONL, covered resource CSV, binding and available pairs together and uses an
exclusive rename. A collision leaves the existing directory untouched.
Choose another name after inspecting the existing run. No ledger means
`ExportFailure.missingLedger`. Incomplete ledgers retain their original
diagnostics. A dropped presentation has no corresponding PNG pair.

For v2, [prepare the run manifest](physical-mac-performance-capture.md#prepare-an-adaptive-run)
from the validated ledger and caller-owned inputs. Supply the separate
review evidence for bundle evaluation. An interruption can leave a hidden staging directory.
No power-loss durability or automatic cleanup on restart is claimed.
