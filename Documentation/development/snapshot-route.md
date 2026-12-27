# Native snapshot route

Run `swift run aegis-demo --snapshot-route-check` with an unobstructed display.
Use `--snapshot-route-check --offscreen` for the same bounded checks without a window.
Use `--snapshot-route-check --preview` for the same presentation checks in
a small floating corner panel that ignores clicks and requests no keyboard
focus. It displays the engine fixture only. There is no desktop capture.
This diagnostic uses generated lab geometry. It does not qualify general game content.

## Origin continuity (#71)

At 60 Hz the box moves 0.125 m per tick for 32 ticks. Its identity and absolute
position survive two changes of local frame at a 1e12 m base. Each crossing
rejects a distant origin before switching. Every frame checks the floor ray
within 1 mm and compares all BGRA bytes against the unshifted frame.
Only the window mode requires a positive presentation timestamp for each tick.
Each visible snapshot session submits one neutral clear before starting
the route. Log its callback separately, including zero. Missing callbacks,
lost visibility and GPU errors fail startup. The clear never contributes
to the 53 route callbacks. No scene ticket may be skipped or retried.

In a local release preview on M1 Max, macOS 27.0.1, the first scene
callback without a startup clear returned zero despite reported visibility.
With the separate clear, both clears reported zero and both sessions joined
53 positive, ordered scene callbacks apiece. Both matched reference pixels
and drained the ledger. The initial drawable was 640×360. This is a short
presentation check, not a sustained frame-rate or native 4K result.

## Lifecycle

Two sessions each fail after the lane and mesh hooks start, unwind in reverse,
retry, reject a second live owner and reset a half-tick remainder. Hold a
submitted frame on a Metal event and a started job on a separate gate. A 10 ms
drain must time out with the registered target retained. The host releases
the gates, waits for Metal, drains jobs within five seconds and checks zero
runtime owners. On M1 Max the first two debug offscreen setups including rollback
took 61.84 and 5.92 ms. Host shutdown took 1.76 and 1.90 ms. These are short
diagnostic samples. Crash containment and long-duration stability remain open.

## Shared residency (#4)

Use `SceneSnapshotRendererBudget.standard.chargingUploadStaging()` with the
renderer’s `sharedBudget` argument for this route. Budget two slots for
the outer snapshot upload, plus any nested skin or overlapping generation
leases. See [ADR 0283](../adr/0283-snapshot-upload-staging.md) for how to
size staging. Rejection keeps the existing generation and releases temporary
charges. A caller can trim optional demand and retry with the same limits.
The default renderer budget retains its earlier resident accounting.

The required bundled lane, optional prefetch, generic renderer, overlapping
target generations and readback staging/retirement share a 64 MiB estimate
limit. The sample keeps one optional pack for the opposite sector. It uses
`StaticMeshPack.readOptionalResident` with a fresh, single-owner decision
from `ResourcePressurePolicy`. Check the full 4 MiB decode peak on the worker
before file access. A stale, future, insufficient or deferred grant returns
`nil`. The ledger still decides actual admission and charges 4,096 bytes
after a valid decode. The grant is advice, not a reservation. Partition a
shared decision before dispatching concurrent loads.

Run `aegis-demo --snapshot-route-check --offscreen --system-pressure` to
exercise native pressure monitoring without presenting a window. It does
not induce pressure. Each session reports 33 sample observations including
startup. Unknown means no system event has arrived. Elevated counts samples
with an active system signal, including repeated readings of a sticky level.
These counts cannot establish how many events occurred.

In the two offscreen modes, `Route residency v1` records report bytes unless
otherwise indicated. Read them in session order.

- With `--system-pressure`, each `pressure` row reports the policy input
  (`sampled`) and last delivered level (`latest`). Both use 0 for normal, 1
  for warning and 2 for critical. Both are omitted before the first callback.
  `normal`, `warning` and `critical` count Dispatch deliveries since session
  startup. An event mask counts once at its strongest level. Dispatch can
  coalesce events. Repeated sampling does not increment these counters.
  `trims` counts actual evictions, while `prefetched` is 1 for a live optional
  asset and 0 otherwise. Follow the full sequence through low-water recovery.
- `replace`, `preserved`, `overlap` and `resumed` describe the private target
  heap on replacement, refusal, overlap with an unfinished command and return
  to the new extent. `alignment` is the maximum alignment Metal requested for
  this generation. `available` is the largest reported allocation at that
  alignment. Rounding and layout can affect this value. It cannot establish
  fragmentation alone. `reserved` covers that heap and `allTargets` includes
  older retained generations. Only this diagnostic waits up to 500 ms after
  resize for the replaced heap's reservation to disappear. Other retained
  generations must remain charged. The check never forces a release.
- `drained` reports the ledger high-water marks and remaining ownership.
  The deliberate denied resize fills the 64 MiB estimate. Process footprint and
  Metal readings are point samples, may overlap and can miss peaks. Compare
  them separately. The check in `Scripts/test-demo-arguments.py` verifies both
  sessions and accepts a quiet OS as unknown. This does not certify recovery
  from actual OS pressure.

The native window samples `NativeResourcePressureMonitor` with the shared
ledger and macOS pressure events. A quiet system can leave pressure unknown
and speculative work deferred. The low, warning and critical ledger marks
are 40, 48 and 56 MiB. Recovery requires two fresh low samples and 50 ms
since escalation. A grant expires after 50 ms. Required crossings can load
directly even if prefetch is deferred. A corrupt reimport must still fail
validation without replacing the active generation or losing a cached pack.

Offscreen verification uses the same ledger with scripted system levels
and a 60 Hz clock. A warning at tick 4 evicts only the optional pack.
Missing telemetry at tick 5 blocks recovery. Normal samples at ticks 6
and 7 restore the pack for the outbound crossing. A malformed optional
refresh at tick 9 leaves the active sector usable. Retry at tick 11.
Critical pressure at
ticks 23–25 forces the return crossing to decode on demand. Require two
trims, one cache hit, one required decode and zero outstanding leases per
session. This does not establish real macOS pressure delivery or physical
memory reclamation.

Frame retirement, runtime shutdown and the last Metal reference release
can happen at different times. After stopping admission and dropping owned
resources, the route, 4K control and replay use
`try await ledger.waitForDrain(timeout: .milliseconds(500))`. The wait
checks the shared budget immediately and at intervals of up to 5 ms of
requested sleep. A late wake cannot certify a drain after the deadline.
Success returns one snapshot with zero leases and zero logical
and estimated bytes. A timeout returns `nil` and task cancellation throws.
Neither frees a retained texture or forgives a charge. A caller sharing the
ledger with other live sessions must coordinate their shutdown first.
The snapshot cannot prevent later admission or certify physical GPU release.

### M1 Max offscreen residency observations

Measured on macOS 27.0.1, M1 Max with 32 GiB, arm64 Swift 6.4 release.
The test source is d5eda022 plus the #4 code and tests in this change.
The binary diff of `Sources Samples Tests Scripts` against that parent has
SHA-256 `36e7ff1e9354c70923e18be6c3d9afa593683ae4845956b3c42a5d57b20429eb`.
Run `aegis-demo --snapshot-route-check --offscreen` with and without
`--system-pressure`. Two sessions per mode matched the parent’s eight SDR
checkpoints, recovered from both denied resizes per session and reached
zero estimated and logical bytes and zero leases.

| Width transition | Target bytes before | With overlap | After retirement | Replaced heap |
| --- | ---: | ---: | ---: | ---: |
| 640 to 512 | 3,997,696 | 5,324,800 | 3,325,952 | 1,998,848 |
| 512 to 640 | 3,325,952 | 5,324,800 | 3,997,696 | 1,327,104 |

The host still owned its startup heap. During resize each private heap reported
zero bytes available at 128-byte alignment. Its used size equaled its size.
The intentionally full ledger peaked at 67,108,864 estimated bytes and
8 leases (limits 64 MiB and 24). Decode, staging and retiring estimates
peaked at 4,194,304, 924,160 and 1,923,584 bytes respectively. Sampled
process footprint peaked at 103,859,280 bytes. Metal allocation peaked at
76,627,968 bytes. Each stayed below the 512 MiB check. These measurements
overlap and do not establish the physical memory of a game.

With `AEGIS_TEST_MEASURED_PRESSURE=180 swift test -j 2 --filter MeasuredPressureReplayTests`
the separate debug [shared grant check](../adr/0152-measured-memory-grants.md)
completed 855 cycles in 180.02 seconds. Measured Metal bytes rose from
393,216 to 17,170,432 with the 16 MiB test buffer and returned to 393,216
with no leases. Both passive route sessions saw 33 unknown readings and
zero pressure callbacks each. An actual elevated macOS notification,
subsequent normal delivery, recovery and coverage of other owners remain open.

Run `python3 Scripts/test-route-soak.py "$(swift build -c release --show-bin-path)/aegis-demo"`
for two separate offscreen runs. Each 390-draw pair must finish within 15 seconds and
keep CPU and GPU p95 below 33.34 ms. Across 300.23 and 300.90 seconds,
the runs submitted 91,260 and 67,080 timed draws respectively. Worst pair
p95 in milliseconds was 0.467 / 0.546 on CPU and 0.871 / 1.242 on GPU.
The final five compared with the first five warmed pairs showed median
process footprint changes of -1,916,928 and -35,291,136 bytes. The corresponding
Metal allocation and file descriptor medians were unchanged.

The separate direct SDR `aegis-benchmark 640 360 240` initially flagged a
p95 increase across three earlier and three later runs. Median GPU p95
rose from 0.43 to 2.60 ms. Submission plus wait rose from 0.86 to 2.83 ms.
A follow-up using 12 matched pairs, reversing the order each pair, found
median paired differences of 0.00 and +0.04 ms, within the original 0.27 and
0.37 ms bands. One submission pair exceeded its band. The benchmark uses
`StreetRenderer`. These observations do not isolate the cause of the initial
variation or establish a speedup, physical presentation or frame pacing.

## Bounded jobs

The session uses one worker and two pending slots. A held worker queues a
required read and a cancellation probe with the same job budget as a prefetch.
A fourth submission must fail with queueFull. Cancel the probe before it runs.
Only an optional grant can start a speculative read. Missing, corrupt or
oversized optional assets delay retry by two ticks. The required loader
still reports the underlying error if the crossing needs that pack. Each of
32 fixed ticks submits one velocity integration and checks its absolute result
against the analytic path. Teardown requires zero queued or running jobs and
zero reserved job bytes. This does not measure throughput.

## Entity continuity

One persistent handle carries typed speed and render identity columns.
Every tick joins both against the selected cell and checks one active row,
its prior position, consecutive tick index and reverse identity lookup.
The motion job consumes speed. The snapshot consumes the resulting position
and identity, retaining the sample orientation and scale. Two cell switches
match the two frame changes in both sessions.

## Generic snapshots

At tick 12 a camera cut has matching previous and current camera poses and
must change the matched image. At each crossing a shared event holds an old frame
while a new immutable mesh table is registered. The old frame must complete
after release and the replacement must change the same snapshot's pixels.
The check does not assert temporal reconstruction history or inspect the
retired frame's pixels. Output comparisons are offscreen on the sampled Mac.

## Scheduled rendering

The scheduled path now encodes both opaque and resolve on the same frame.
The caller reserves a separate BGRA output in the ledger, rounding Metal's
heap estimate to the next VM page for a standalone allocation. Blending
uses that destination after resolve. The route leaves the graph attachments
untouched. Raw scheduled pixels must match the direct reference byte for byte.
A visible run reads the final drawable before presentation and checks its
bytes against the expected result including the history row.
At ticks 22 and 28 hold a scheduled submission pending, reject a zero width
without changing the reservation and resize between 640×360 and 512×288.
Require overlapping reservations, old frame completion and successful drawing
at the new dimensions. Both directions passed offscreen on M1 Max. Visible
presentation remains open.

## Sector activation (#11)

At ticks 8 and 25 decode the destination's authored lane pack on the job
queue. The first attempt injects truncated JSON. Check unchanged pixels,
old lane ray and tile path before retrying. Stage the replacement renderer,
Jolt box and walkability tile under a common manifest revision, then switch
together on the main actor without suspending. Each two-metre cell uses
a different bundled material on an eight-metre mesh at the cell origin. Collision
and navigation cover only the active lane, with 1 cm collision padding at
its ends. Both directions passed offscreen. This exercises sample-owned
activation, not general asset discovery or asynchronous streaming latency.

## Heightfield seam

The fine tile has eight cells per side and the coarse tile has four. Both
span two metres. The fine east edge joins the coarse west edge. Compare
17 shared edge samples and check the Jolt lane hit against the height query
and an independent interpolation of the indexed render triangles within
1 mm each tick. Omitting either tile must change pixels at each crossing.
Both directions passed offscreen with explicit metallic-roughness materials.
The default procedural shading failed exact origin parity in the first trial.
Collision follows only the trough centre. Mixed corners and general terrain
collision are outside this check.

## Rig samples (#14)

Bind the bundled mesh and weights to a route-owned two-joint hierarchy and two tracks. Compare all 72 GPU positions with CPU skinning within 0.00001 m. Reject the
track with a key beyond the clip duration, then accept its valid duration.
Blend one pose from each clip at nine weights and run the Metal deformation
pass during setup. Register the resulting eight-vertex meshes in the same
snapshot table. The route advances to the second pose at tick 16 and back
at tick 32. With all other inputs fixed, start, midpoint and end images must
differ. The final scheduled frame must match the initial direct image
from before the first movement. The moving tick 1 is already 0.125 m ahead.
At ticks 8, 16 and 32 compare the live scene to a direct draw that changes
only the rig back to its starting pose. Require a visible pixel difference
in the first two comparisons and exact reset at tick 32.

This covers precomputed poses. Temporary deformation buffers have a separate
8192-byte limit and are excluded from the shared route ledger. This is a lab
rig, without independent game content, continuous skinning, import or
retargeting coverage.

## Combined release check

On Apple M1 Max, macOS 27.0.1 (26A434), Swift 6.4, the release executable
passed two 32-tick offscreen sessions including the final reset comparison.
Before the denial test was added the ledger peaked at 22,979,384 estimated bytes per session
and ended with zero leases. This excludes driver overhead and CPU copies.
The earlier residency-only measurement above predates the later integrations.
The windowed attempt timed out with the window occluded. No visible motion,
presentation cadence or independent game qualification is asserted.

## Integrated route diagnostics

The following checks extend the same 32-tick route. They use only original
sample meshes, the bundled lane and a two-panel corner with shared painted
trim. The opt-in route runs these serially on a Metal device. It is a
diagnostic with synchronous readbacks and no frame-rate target.

```sh
swift build -c release --force-resolved-versions -j 2
.build/release/aegis-demo --snapshot-route-check --offscreen
python3 Scripts/test-snapshot-restart.py .build/release/aegis-demo
python3 Scripts/test-route-captures.py .build/release/aegis-demo
```

Use the window command above to require positive presentation timestamps.
For an inspectable export run the release binary with
`--snapshot-route-check --capture` in a fresh working directory. It creates
`aegis-route-captures` exclusively, with tightly packed top-down BGRA8 sRGB
frames and a JSON digest manifest. Require successful process exit before
accepting an export. Use the restart script for the disposable slot commands.
It creates its own temporary working directory and never opens a game save.

### Autosave across rendered frames

```sh
python3 -B Scripts/test-snapshot-restart.py .build/release/aegis-demo --autosave
python3 -B Scripts/test-snapshot-restart.py .build/release/aegis-demo --autosave --preview
```

The first run stays offscreen. The second needs an unlocked display and
uses the nonactivating panel. Each invokes `--snapshot-route-check --autosave-slot`
in a fresh directory. The control session takes the same snapshots without
writing. The next session submits at the end of ticks 8 and 16 to the
runtime's single shared worker. The second submission requires the first
ticket to have succeeded. Both sessions must match raw checkpoint pixels
and state, then drain all jobs and reservations. Fresh processes verify
the goal and the earlier bookmark after truncation.

The report measures encoding and admission (`submitMS`, at most 5 ms) and
wall time through the next main scene draw (`wallMS`, including synchronous
checks). Only preview reports the interval between the last presentation
before submission and the next one. At tick 8 the prior drawable includes
the local-light check. Both sessions must join all 53 scene callbacks.
Require adjacent callback ordinals at matching positions, at most 100 ms
per interval, and at most 33.34 ms increase over control. Missing or zero
scene timestamps fail the run. Two samples in fixed order cannot separate
cache warming or display scheduling from I/O cost. This is a diagnostic,
not sustained pacing, frame-rate or independent consumer evidence.

### Entity and sector continuation

Run the [restart check](../../Scripts/test-snapshot-restart.py) in a release build on a local Mac with Metal.

```sh
swift build -c release --jobs 2 --force-resolved-versions
python3 -B Scripts/test-snapshot-restart.py .build/release/aegis-demo --world
```

The script owns a new temporary directory. Keep the working directory
private and the owner serialized if invoking the commands directly.
Each command uses `aegis-route-disposable` under that directory.

| `aegis-demo --snapshot-route-check --world-slot` operation | Effect |
| --- | --- |
| `autosave` | Exclusively create a new slot. Run control and save sessions. Commit ticks 8 and 28 through the runtime writer. |
| `restore` | Validate the latest intact generation and rebuild the actor, rendered sector, collision and navigation in a fresh session. Simulate the next tick directly. Leave the files unchanged. |
| `migrate` | Convert a valid legacy bookmark to the current sample schema through [generation-bound replacement](checkpoint-versioned-replacement.md). Refuse a changed prior, unsupported version or repeated conversion. |
| `interrupt` | Test process only. Exit 73 after sync and before rename on a legacy migration. The next successful write reclaims the staging file. |

The original `--record-slot`, `--restore-slot` and `--autosave-slot`
commands retain the four-field outbound format. Writers sort keys for
repeatable bytes. The reader still accepts historical key order and
migration preserves the exact previous generation. A legacy bookmark at
tick 8 or 16 implies one crossing, known components and a fixed set of
visited cells. The [new reader](../../Samples/NativeWindow/RouteWorldSave.swift)
can reconstruct those fields in memory without rewriting the file.
New records wrap the state in a canonical V2 envelope. Only the two
outbound inspection points and the return point at tick 28 are supported.
The actor's persistent ID is rebound to a new handle. One local ECS tick
is added to the saved tick offset on continuation. No input prefix runs.

Actual state and 640×360 offscreen pixel hashes for 8→9 and 28→29 must
match the uninterrupted run. Use the additional 16→17 control frames
to check migration across the turnaround. Submissions must take at most 5 ms, storage
operations at most 100 ms, and a restart including setup and teardown at
most 15 seconds. Allow 30 seconds for the two paired sessions. Limit each
payload to 512 bytes, the directory to 4 KiB and observed child RSS to
less than 512 MiB. The writer reserves 1 MiB. The script checks interruption,
checksum damage, truncation, valid checksums on invalid state, migration,
retry and refusal to overwrite. The reader can recover a torn generation.
It stops on an intact generation with an unrecognized or inconsistent payload.

These bounds apply to this two-sector sample. Display timing, independent
consumer integration, concurrent writers, hostile storage and power failure
require separate evidence. See [ADR 0285](../adr/0285-entity-sector-continuation.md).

### Compare independent consumer PNG exports

For two fresh local exports of the same route, specify the expected width, height
and the complete list of named checkpoints in route order. For example, with
two 1024 × 576 views named entry and exit, run

```sh
swift Scripts/compare-route-png.swift 1024 576 first second entry.png exit.png
python3 Scripts/test-compare-route-png.py
```

Use trusted local 8-bit SDR PNGs. This macOS probe compares decoded,
premultiplied sRGB bytes. It reports the first changed pixel in buffer order.
It checks only the requested names, rejects reused files and ignores metadata
differences that leave decoded pixels unchanged. Supply 1–32 unique ASCII
basenames, at most 32 MiB and 4096 chunks per still PNG,
4096 pixels per axis and 67,108,864 pixels total
per export. Keep the original frames and record the camera path, render
settings, revisions and device separately. Matching images alone establish
neither visual quality nor physical presentation.

### Persistence, resize and materials

* **#146** Save tick 8 and tick 16 after the outbound crossing. Compare
  absolute position, sector 1, the reach-three-metres objective and image
  hash in a new process. Truncate the latest record and require the first
  one back in a third process. The slot limit is 4096 bytes and each
  child has 15 seconds. This reconstructs an inspection frame. Continuing
  play from arbitrary state, concurrent writers and power loss are excluded.
* **#4** Fill the shared 64 MiB estimate limit before each valid resize.
  Require shared-budget rejection, unchanged reservation, the identical
  old texture and pixels, then successful retry under a pending submission.
  The retained target reservations on M1 Max were 3,997,696 and 3,325,952
  bytes. Both sessions drained to zero. The synthetic reservation drives
  the peak. Separate lighting and motion diagnostics, CPU images, driver
  resources and physical memory pressure are outside the ledger.
* **#55** At both crossings replace a panel material with a previous frame
  blocked on a Metal event. Read the old submitted panel back and compare
  the second panel in isolation before and after replacement. Both trim
  submeshes use one authored material value. The explicit street projection
  requests its texture twice and uploads it once. Generic snapshots still
  have mesh-local material handles. This is no global registry or hot reload.

### Lighting and weather

The explicit street path projects selected live route positions into an
HDR intermediate at 640×360. It has its own renderer and camera controls.
It does not add those passes to the generic snapshot API.

* **#73** Compare repeated zero-stop SDR output, a clearcoat-off control
  and eight manual 0.125-stop increments up to +1. Require every increment
  to change output and a zero-stop reset to reproduce it. The offscreen
  reference passed. Window presentation is still unverified. No automatic
  exposure or HDR display qualification follows.
* **#31** Use 33 point and spot candidates with one excluded by the view
  mask. Require 32 ordered selections and submissions. Reject 33 matching
  emitters. At ticks 8, 12, 21 and 25 remove each type independently and
  require changed pixels. Compare the full image before and after origin
  translation. An initial one-channel difference at tick 12 disappeared
  after interpolating eye-relative positions for local lighting.
* **#74** Compare the moving actor's box proxy at tick 8 against the same scene with
  the caster removed on each of two shadow paths. Outside the silhouette,
  require a green-channel drop of at least eight codes on at least 16
  pixels, at least 50% overlap relative to the larger mask and no more
  than 0.25 variation in the candidate/reference area ratio near the split.
  At 9, 12.99, 13, 13.01 and 17 m the fixed and two-range maps overlapped
  on 580, 271, 281, 278 and 136 pixels respectively. This samples one
  receiver region. It cannot rule out artifacts elsewhere.
* **#74** Blend two authored 8×4 sky probes at nine weights. Compare
  diffuse radiance on three axes within 0.00001, each nonzero SDR change
  against twice the mean change, an exact reset and a four-metre rebase.
  The first projection accidentally included fixed street lamps. The
  corrected PBR room is translated 64 m beyond those fixtures. This
  covers the controlled diffuse projection only.
* **#17** Sample one weather timeline at ticks 1, 8, 16, 25 and 32.
  Replay each state and its image. Removing haze or wetness independently
  must change the final image. A stopping-distance query at the lane hit
  changes from true to false as grip falls from 1000 to 550 per mille.
  This is an authored gameplay estimate. Jolt friction and the trajectory
  are unchanged.

### Motion and visual checks

* **#10** Compare projected rigid motion with a pinhole calculation to
  0.01 pixel. The actual scheduled images and matched no-actor frames
  supply a seven-pixel front-face history blend. Per session, 25 frame
  pairs passed the projection comparison, seven resets suppressed reuse,
  71 newly exposed samples retained the current background and four
  channel values changed after blending. The CPU row now feeds a second scheduled draw before readback and
  optional drawable copy. Reset frames have no overlay. Require every byte
  to equal the original frame plus the expected row. Preserve the raw frame
  for subsequent history, capture comparisons and checkpoint recovery.
  The window still needs a positive presentation timestamp.
  A separate axis-aligned GPU
  diagnostic projects the actor and panel with controlled subpixel shifts
  and the mixed temporal resolver. Its five resets, 27 exposed samples
  and 12 accepted foreground taps belong to that projection. Neither path
  establishes full-screen reconstruction, skinned motion or MetalFX quality.
* **#184** Compare two sessions at ticks 1, 8, 12, 16, 22, 25, 28 and 32
  with zero differing bytes allowed. Ticks 22 and 25 use 512×288. The rest
  use 640×360. Deliberately omit the camera cut at 12 and require rejection.
  The export script checks independent processes, immutable output folders
  and one changed byte. This is a repeatability check on one device, not
  an independent visual baseline or human art review.

## Rigid projection output (#10)

Run `.build/release/aegis-demo --snapshot-route-check --offscreen`.
In each 32-tick session, the opaque pass stores the 640×360 depth used for
contact visibility. Reject a 320×180 output before encoding the correct mask.
Require covered pixels above 0.99 and below 0.95. Check the added ambient
term in all RGB channels within 0.01. On M1 Max there were 800 covered
samples below 0.95 per session across the frame sequence.

Compare resolved RGB with a CPU reconstruction using the recorded motion and
contribution mask within 0.001 per channel. Require zero contributions at
all five resets. On tick 12 reject a mismatched MetalFX input and resolve
at native size. The tested device produced 31 spatially upscaled 960×540
frames and one 640×360 fallback. Unsupported devices use native size throughout.
The SDR output must vary spatially. This does not measure MetalFX fidelity
or temporal upscaling. These serial diagnostic textures, readbacks and CPU
history are outside the shared route ledger and never drive the main display.

The December 14 M1 Max run reported an online internal screen and a visible
640×360 layer. The first drawable callback returned zero. The route stopped
at that gate. Visible origin, graph, pose, motion, PBR and weather checks
remain open. Offscreen readback cannot satisfy them.

## Allocation-driven sample quality (#70)

At tick 21 use the current Metal allocation as the baseline for a controlled
test. Warning begins 8 MiB above it, critical at 24 MiB and recovery requires
two fresh samples below baseline plus 4 MiB. At tick 22 hold a temporary
16 MiB private Metal buffer during sampling. Reserve it on the same resident
ledger before allocation and release the lease after sampling. The pressure
policy requests a smaller
view through the sample's choice of 512×288 under pressure and 640×360 at
normal priority. Require the reduced size through tick 27 and full resolution
at tick 28. Both changes must still pass the denied resize and retirement
checks. The measured device readings are separate from the 64 MiB ledger.
An initial tick 25 sample included transient allocations and prevented
recovery. The final check samples at 27 and 28 after the intervening work.
Driver allocation lifetimes may still affect this deliberately narrow test.

This is an offscreen policy fixture. It does not select production profiles,
alter the [host cadence policy](../adr/0153-adaptive-host-cadence.md) or
establish OS pressure, sustained performance or a visual quality improvement.

On the M1 Max release run the four Metal readings were 59,850,752,
76,627,968, 59,179,008 and 59,179,008 bytes. The two independent capture
exports matched and the changed-pixel control was rejected. The new rig has
a different pivot and two authored clip endpoints, so its capture digest
differs from the earlier bundled clip run.

## Native resolution offscreen control

```sh
.build/release/aegis-demo --snapshot-route-check --4k-offscreen
```

A second render of each of the same 32 snapshots uses 3840×2160 internal
and output pixels. It shares the scene, renderer, game clock, sector moves,
rig poses and cuts with the small route. It omits the small route's CPU
history overlay and extra lighting and weather draws. The sampler rejects
stale adjacent images, compares all 32 digests across sessions and checks
the eight full-size direct references per session after changing the first
byte of the shared readback. Camera-cut, rig and motion controls still run
in the ordinary view. The two views have separate budgets. A 160 MiB
allowance covers the extra graph target heap, resolved texture and readback.
Require both pools to drain after use.

Timing covers 64 serial scheduled renders with readback. CPU submission
ends after commit. Wall time ends on completion. Hashing, direct checks,
the smaller view and gameplay are outside these intervals. Thermal states
and the two separate process and Metal peaks are sampled once per tick.
There is no presentation, quality review or FPS result here. See the
[physical contract](physical-mac-performance-capture.md) for those gates.

## Local release observations

On 2026-12-17 the Apple M1 Max with 32 GiB and macOS 27.0.1 ran the
release candidate based on `0024ec6`. The eight BGRA checkpoint records
matched the pre-change run. The SHA-256 of `frames.json` was
`6a26d7ac30ecc37afce1fde1b28eefc5e9434792c04a0912107f367cfe7204d2`.
Both sessions recovered the old view on denial, changed size twice and
ended with zero outstanding leases. The smaller standalone texture needed
671,744 bytes for a Metal heap estimate of 663,552 bytes. The original
reservation stopped at the first resize. The page-rounded charge allowed
the run to complete within the original limit.

The additional control passed 32 replay and 16 direct comparisons, with
zero presented frames and zero outstanding control leases. One run reported
p95 CPU submission 0.052 ms, GPU 1.063 ms and serial 1.773 ms including
readback. Peak sampled footprint was 245,433,328 bytes, peak Metal allocation
207,355,904 bytes and the control's peak estimate 135,020,544 bytes. Keep
these counters separate. Thermal samples were nominal. This is a small
diagnostic scene. The 3456×2234 active mode at 120 Hz failed the native
3840×2160 display check. The physical performance target remains open.

## Outstanding presentation evidence

The historical callback result above describes an earlier run. For the
current snapshot route require a completed command and an individually
registered drawable callback for every visible submission. In each
session, require 53 positive, strictly increasing timestamps at or after
registration with a visible window. The 32 simulation frames are interleaved
with five weather views, four lighting views, ten exposure views including
reset, and both denied-resize recoveries at the old size. A missing,
occluded, stale or dropped frame fails the check. The count is unrelated
to FPS. The offscreen control cannot satisfy any of these presentation gates.

The four remaining experimental snapshot capabilities are core math,
skeletal animation runtime, render graph and resource lifetimes, and rigid
motion vectors. The broader historical visual targets are retained below
for context. Shelter traversal belongs to the separate room route.

| Scope | Required visible evidence |
| --- | --- |
| Core math | Stable moving entity across both origin changes with no jump |
| PBR materials and HDR | Fixed-exposure SDR material separation, eight transitions and reset |
| Skeletal animation runtime | Deformation through the blend and return to the initial pose |
| Render graph and resource lifetimes | Scheduled frames across both resize generations and denial recovery |
| Rigid motion vectors | Motion history consumed in presented output across cuts and newly revealed background. The bounded blend now reaches the output texture. Its presentation remains unverified. |
| Environment simulation | Presented rain transition synchronized to the lane grip query |
| Snapshot atmosphere | After environment verification, run the [room route](room-route.md) through shelter, return and cut reset |
