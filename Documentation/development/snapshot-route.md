# Native snapshot route

Run `swift run aegis-demo --snapshot-route-check` with an unobstructed display.
Use `--snapshot-route-check --offscreen` for the same bounded checks without a window.
This diagnostic uses generated lab geometry. It does not qualify general game content.

## Origin continuity (#71)

At 60 Hz the box moves 0.125 m per tick for 32 ticks. Its identity and absolute
position survive two changes of local frame at a 1e12 m base. Each crossing
rejects a distant origin before switching. Every frame checks the floor ray
within 1 mm and compares all BGRA bytes against the unshifted frame.
Only the window mode requires a positive presentation timestamp for each tick.
Offscreen parity passed on M1 Max. The window was occluded, leaving presentation open.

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

The required bundled lane, optional prefetch, generic renderer, overlapping
target generations and readback staging/retirement share a 64 MiB estimate
limit. At tick eight the route drops the optional 4096-byte reservation,
checks required identity and recovers the prefetch. Both debug sessions
peaked at 15,672,144 estimated bytes and ended with zero leases. This is
scripted shedding. No OS pressure delivery or physical memory claim is made.

## Bounded jobs

The session uses one worker and two pending slots. A held worker makes the
required and optional asset requests contend. A fourth submission must fail
with queueFull. Cancel the queued prefetch, then decode it on retry. Each of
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

Every scheduled frame matches the direct reference byte for byte offscreen.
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

Use the bundled two-joint rig and a sample-owned lift track. Reject the
track with a key beyond the clip duration, then accept its valid duration.
Blend one pose from each clip at nine weights and run the Metal deformation
pass during setup. Register the resulting eight-vertex meshes in the same
snapshot table. The route advances to the second pose at tick 16 and back
at tick 32. With all other inputs fixed, start, midpoint and end images must
differ. The final scheduled frame must match the initial direct image.

This covers precomputed poses. Temporary deformation buffers have a separate
8192-byte limit and are excluded from the shared route ledger. This is a lab
rig, without independent game content, continuous skinning, import or
retargeting coverage.

## Combined release check

On Apple M1 Max, macOS 27.0.1 (26A434), Swift 6.4, the release executable
passed two 32-tick offscreen sessions including the final reset comparison.
The combined ledger peaked at 22,979,384 estimated bytes in each session
and ended with zero leases. This excludes driver overhead and CPU copies.
The earlier residency-only measurement above predates the later integrations.
The windowed attempt timed out with the window occluded. No visible motion,
presentation cadence or independent game qualification is asserted.
