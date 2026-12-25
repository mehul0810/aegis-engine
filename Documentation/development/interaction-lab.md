# Snapshot interaction lab

This opt-in engineering sample connects the generic snapshot host to game-owned
actions, an AppKit overlay, a fixed-step entity store and a Jolt box. It uses
procedural meshes and two logical cells. The cells share a collision world.
The separate streaming tests exercise asynchronous loading and rebasing.

## Run and control

On a Mac with Metal, run `swift run -c release aegis-demo --snapshot-interaction-lab`.
Launch the box when **Ready** appears. Wait for it to settle before the next
launch. The HUD shows the cell number, and an optional crossing caption lasts
120 simulation ticks. The lab uses adaptive presentation up to 120 FPS
and a separate 60 Hz simulation clock.

| Action | Keyboard | Extended controller |
| --- | --- | --- |
| Launch | Space | West face button |
| Pause or back | Esc | Menu or East |
| Move selection | Up or Down | D-pad up or down |
| Select | Return | South |
| Scroll long text | Left or Right | D-pad left or right |

Pause and choose **Settings** to change the text size, contrast, captions or
launch binding. Launch keys are Space, J and E. Gamepad choices are West and
North. Going back without choosing preserves both bindings. The previous
selection is restored when leaving a submenu. Preferences last for the
session. Focus loss or controller disconnect pauses play. Resume explicitly
after returning. The clock discards suspended time.

## Walk, drive and leave the coupe

Run `swift run -c release aegis-demo --snapshot-interaction-lab --drive`.
The dry practice yard reuses the residential lab's coupe, wheel geometry
and walking figure. It uses a 1,000 kg chassis with a 2.68 m wheelbase,
1.6 m track and the crossing controller's spring and drivetrain settings.
It does not read residential saves.

1. Walk toward the car with Left. Use the arrow keys or D-pad to walk.
2. Within 2.4 m of the seat anchor, tap Space or West to enter.
3. Hold Up to drive forward. Steer with Left and Right. Down brakes through
   a direction change before reversing. Release Up and Down to brake.
4. While driving, toggle the passenger view with C or the left shoulder button.
5. When parked with the steering centered, hold G or the right shoulder
   button to open both hands and draw them away. Let go to regrip.
   Steering or accelerating also requests a regrip. Keep the direction
   held to move once contact returns.
6. When stopped, tap the same interaction button to exit. A moving or
   obstructed car retains its driver. Walk away or approach again.

Use the same pause and settings menu as the box lab. **Vehicle controls**
remaps entry and exit. Release held directions after resuming.
The sample selects one controller per tick from the world's
[driver record](../adr/0253-vehicle-seats.md). Entry and exit immediately switch between
the walker and the same figure seated behind glass. Exit restores the
exterior camera. The passenger camera omits the glass. The sample builds
13 steering poses and 30 release poses once using two-bone arm reaches. Each tick moves at most
one stop toward the requested lock. The steering wheel turns up to 0.60
radians and the front wheels steer up to 0.26 radians. These discrete
poses, eight walking poses, simplified colliders and moving shadow proxies
are diagnostic. Door choreography, finger collision, pedal motion, tyre
deformation and crash response remain outside this check.

### Hinged driver door

Run `swift run -c release aegis-demo --snapshot-interaction-lab --drive --doors`.
From the starting point, hold Left for about one second and Down for about
half a second. Stand beside the rear driver-side wheel, clear of the panel.
Press Space or West to open, then press again before handoff to reverse.
When parked with the wheel centered and hands on the rim, the same control
starts exit. The baseline `--drive` retains its instant handoff.

At 60 Hz the door opens 78 degrees over 36 ticks and closes over 36.
The panel, trim, handle and mirror turn together. The driver window stays
lowered and the remaining windows share one glass shell. Braking stays on
and movement input is ignored through closure. With the door held open,
the figure approaches for 48 ticks, lowers and turns over 96 ticks, then
takes the rim over 30 ticks. Exit runs this sequence backwards. The camera
follows from outside. The original controller owns the capsule until the
final clearance check. Cancellation retraces the poses before closing.

This diagnostic uses 20 prebuilt bend poses with [vertex interpolation](../adr/0132-snapshot-metal-library-artifact.md#abi-16-and-optional-vertex-interpolation) along a 60 Hz path and two-bone leg reaches.
It does not sweep the animated limbs against the cabin, simulate handle
contact or door impacts, or offer a passenger-side fallback.

The yard checks a 1.25 m horizontal radius around the hinge against its
four fixed walls and adds 0.36 m for the walker. Only near-level poses
(up Y at least 0.9995, chassis center within 55 mm of 0.75 m) qualify.
See [seat previews](../adr/0253-vehicle-seats.md#preview-before-opening-a-door)
for the independent capsule sweep and final ownership check.

The interaction check adds 1,154 ticks per input mapping. Reject a player in
the swing area. Freeze at half travel for a five-second interruption,
resume, cancel, reverse after 96 traversal ticks in each direction, then enter and exit with movement held. Require identical
traces, four contacts, speed below 0.05 m/s while transferring, at most
0.06 radians per tick, one ownership change per full opening, return within
5 cm of the original approach and p95 updates below 10 ms.

Run `aegis-demo --snapshot-interaction-metal-check --capture-door` in a fresh
directory. Inspect `closed.bgra`, `opening.bgra`, `open.bgra` (just before full opening) and `seated.bgra` in `aegis-door-captures`. These are
640×360 BGRA8 sRGB. Each has a matching `<name>-control.bgra` showing
the same camera, vehicle and figure with the door shut. Compare each
frame with its own control because the follow camera moves across ticks.
Entry transfers at tick 606 and exit at 1,117. The four additional
`enter-lower`, `enter-pivot`, `exit-pivot` and `exit-lower` pairs remove
only the actor in their controls. The `enter-plant`, `enter-seat`, `exit-seat`
and `exit-plant` pairs use a side camera at bend ticks 48 and 62. They
also remove only the actor. Require exact repeats, no change at
rest and over 100 changed pixels in each other pair.

Check one body and head per snapshot, at most 70 mm root and 100 mm head
socket travel per tick and at most 5 mm error retracing both on cancel.
In the authored chassis frame check sole height within 15 mm of ground
through bend tick 28 and a crown proxy at or below 1.32 m while its lateral
distance from center is 0.65–0.95 m.

For all 97 bend samples in the reversible track, require continuous support
at the trailing sole or the pelvis ring center. Allow 15 mm sole height error
and 10 mm horizontal drift at the ankle projected onto the sole plane.
Keep ground support through bend tick 62. During ground support, limit
both ankle and sole cap center displacement to 10 mm per tick in 3D.
On devices supporting temporal MetalFX, the same `--capture-door` check also
runs nine offscreen HDR frames through `SceneSnapshotRenderer.encodeTemporal`.
It fixes the side camera, omits the window shell and reads motion in 640×360
input pixels plus a finite, nonblack center sample of the 1280×720 output.
The scaler output and motion have a 9 MiB logical texture budget, excluding
input targets and MetalFX internals. Changing only the blend, then replaying
through the next pose key, must each move at least 20 pixels by over 0.1 px.
Initial, held, cut and post-rejection frames must stay within 0.05 px of zero.
The rejected frame uses glass. The next pair must resume motion.

On the reactive reveal path, the lab then bypasses reconstruction explicitly.
Call `HDRTemporalUpscalePass.invalidateHistory()` before native rendering when
skipping temporal work without advancing the frame ID. This invalidates reuse
even for a consecutive ID. It does not wait for completion or release resources.
The lab uses `SceneSnapshotRenderer.encode` with the native 1280×720 targets
for identical opaque and glazed views. All channels must be finite and more
than 100 pixels must differ by over 0.001 in at least one linear RGB channel.
Retrying that logical frame without glass must reset motion, and the next pose
must move again. This checks fallback and recovery only.

Use one serial scaler per view. Clear and store opaque HDR and depth, consume
output on the frame, submit and check completion before reuse. At most 1,024
input instances and 2 million visible indices are supported. A skipped frame,
identity change, unrelated mesh, rebase or cut resets history for the view.
Adjacent registered poses require identical materials to carry history.
Use a new cut epoch for semantic discontinuities. The indexed snapshot
motion pass [repeats the color projection](../adr/0268-snapshot-motion-depth.md)
and requires equal hardware depth. Equal-depth ties cannot identify the
winning primitive. This check does not qualify
general skinning, transparency, temporal image quality or presentation.

Compare each plant view with both endpoint meshes under the same root,
camera and lighting. All three images must differ. The endpoint files
use `-lower.bgra` and `-upper.bgra` after the plant view name. Each
`Plant sample` line reports bend tick, ankle XYZ and sole cap center XYZ
in chassis-local metres for the shared reversible track.
The shoe can pivot around this point. The last approach step and the
first bend samples must share the same stance mesh. The ring center must
reach the central rectangle of the cushion top within 10 mm vertically
before the trailing foot lifts. Require at least two ticks of overlap and
reject a premature lift, lateral slip or missed cushion. Use the displayed
mesh and live root together. These bounds describe fixture anchors.
They do not measure anatomical accuracy or guarantee mesh clearance.

### Boarding reveal reference

On macOS 14.4 or later with reactive MetalFX support, the same door command
compares two serial HDR scalers. The second uses
`HDRTemporalUpscalePass(..., revealMode: .localCorrection2x, maximumTextureBytes: ...)`.
Its 17 MiB texture budget covers 74 bytes per input pixel for motion, depth
history, mask, recovery state and both 2x HDR outputs. Use the scaler's
`requiredInputUsage` when allocating the input. For the original mask-only
path use `depthReactivity: true`. The caller owns the input targets. On unsupported devices keep the original
initializer or the established native/spatial fallback. An unavailable
comparison has no quality verdict.

The fixed bend-48 camera and root show weight zero, weight one, then a
hold. The mask must reject the entire initial frame, mark 20 through
23,040 of 230,400 inputs during the change and clear completely on hold.
The comparison uses zero jitter to isolate deformation. The analytic
moving quad test separately changes both pose and jitter. The lab copies
the following little-endian, row-major planes in the existing new-only
`aegis-door-captures` folder alongside the ordinary BGRA captures.

| Files with the `reveal-` prefix | Contents |
| --- | --- |
| `before.depth32f`, `after.depth32f`, `empty.depth32f` | 1280×720 native depth before and after the change and with the actor removed |
| `reference.rgba16f`, `baseline.rgba16f`, `candidate.rgba16f` | 1280×720 native color and the original and masked 640×360 reconstructions on the changed frame |
| `corrected.rgba16f` | 1280×720 local correction applied to the same masked result |
| `mask.r8` | 640×360 candidate reactivity on the changed frame, 255 for rejection |

Compare RGB after mapping each nonnegative channel x to x/(1+x), clamping
negative values to zero first. Report mean absolute error over the full
image, over native depth increases above 0.0002 and over the subset where
the final depth matches the empty scene within 2⁻²⁴. This last control
excludes receding body surfaces. Require at least 20 samples in each
region. Each candidate has its own verdict. An error more than 0.002 above
the original baseline in any region rejects that candidate. Local
correction must also preserve or improve the masked result on newly
exposed background. Compare
`Local correction MAE` in exposed background, depth increase and whole-frame
order. On this first change, unmarked pixels must match the masked result
exactly. Command success means capture and measurement succeeded. The
separate verdicts are diagnostic and grant no rollout. This discontinuous pose change cannot establish continuous motion
quality, physical frame costs or the mixed MetalFX reveal gates.


### Replay and inspect

`--snapshot-interaction-check` replays 688 ticks each through the keyboard
and controller mappings. Require identical car motion, hub poses, player
and camera state, four contacts per tick and exactly two transfers. Refuse
distant entry, walk 2 m, enter, drive beyond 5 m with a heading change
above 0.01 radians, refuse exit above 3 m/s and reverse below −1 m/s.
Focus loss or disconnect pauses five seconds without advancing. Resume,
brake below 0.05 m/s, exit and walk over 1 m. Require p95 below 10 ms per
input and simulation update and under 128 MiB externally measured process
RSS for this headless release command.

Check all 26 wrist-derived rim anchors and the 0.30 m upper arms and
0.26 m forearms within 1 mm. Limit adjacent wrist steps to 25 mm and elbow
steps to 40 mm. Reject an unreachable grip and out-of-range lock. Compare
live axle steering with the selected lock within 0.001 radians.

The public [RingContactSurface](../../Sources/Core/RingContactSurface.swift)
describes a round rail in local metres. Supply a ring axis and a radial
reference to choose the start of the grip. For a ring in the XY plane,
positive travel from +X about +Z moves toward +Y. An angle of zero on the
tube faces outward and π faces inward. Rotate and translate the local
contact into the rig space. Invalid radii, ambiguous axes and out-of-range
travel return `nil`.

The coupe places four fingers around the outside and the thumb inside.
At 13 steering stops the `Coupe digits` check transforms all ten digits
back into wheel coordinates. For each digit, sample the same skin triangles
used for drawing at vertices, edge midpoints and centroids. The minimum
signed distance to the analytic 18 mm tube must lie within ±1 mm. Require
at most 1 mm of vertex drift from neutral, fingers reaching the far side,
opposed thumbs above the spokes and rejection of a 5 mm displaced grip.
Each of the four finger bases must lie inside the palm’s final two rings
with a 1 mm margin at both ends. A displaced base must fail.
This samples the digit surfaces only. It cannot exclude intersections
between samples, with the faceted spokes, with other digits or at the palm.

The separate parked replay uses 1,128 fixed ticks for each input mapping.
The first 18 release steps unwind the digits along the tube tangent.
The next 12 move the hands 105 mm toward the driver. After 45 mm of
withdrawal the fingers curl slightly, with the little finger curling
the most. Reversing follows the
same poses in reverse order. Check every partial opening, a five-second
focus loss or controller disconnect and a drive request while fully open.
Require the same seated controller, four contacts, speed below 0.05 m/s
and neutral steering until the hands return. Reject sampled digit
penetration over 1 mm, finger-vertex steps over 25 mm, wrist steps over
15 mm, elbow steps over 25 mm and final clearance below 30 mm. Keep the
same headless timing and process limits. These fixed-tick poses do not
establish subframe interpolation, grasp force or general hand collision.

`--snapshot-interaction-metal-check` renders ticks 30, 190 and 688 at
640×360 with at most 32 instances. For each fixed camera and lighting
setup, require over 1,000 changed pixels when removing the coupe and
over 100 when removing the walker on foot. Require zero walker difference
while driving and identical repeated full frames. At tick 190 require
over 20 changed pixels removing the driver from the exterior view, over
100 removing glass and over 1,000 removing the driver in the passenger
view. Require over 200 changed passenger pixels at neutral steering and
again with only the arms returned to neutral and the rim held turned.
The renderer has a 64 MiB logical resource limit.

Add `--capture` in a
disposable working directory to create `aegis-drive-captures/tick-N.bgra`
(tightly packed BGRA8 sRGB, 640×360). Alternatively use
`--capture-cabin` for `turn.bgra`, `neutral.bgra` and `empty.bgra` in
`aegis-cabin-captures` at tick 190. An existing directory is refused.
Use `--capture-grip` separately for `held.bgra`, `opening.bgra`,
`released.bgra` and `recovered.bgra` in `aegis-grip-captures`. Compare
each passenger frame against the same chassis and camera with a fixed
grip. Require byte-identical held and recovered views and matching controls,
over 100 pixels changed after unwinding and over 500 after withdrawal.
Repeat each frame and compare culled and complete submissions exactly.
These comparisons establish mesh visibility on the sampled frames only.

## Reproduce the windowless checks

```sh
swift build -c release
.build/release/aegis-demo --snapshot-interaction-check
.build/release/aegis-demo --snapshot-interaction-metal-check
.build/release/aegis-benchmark --scene-snapshot-culling-report
swift test -c release --filter EntitySimulationTests
swift test --filter 'NativeSceneInputTests|NativeSceneOverlayTests|PhysicsWorldTests|ContactDeliveryTests|WorldSectorStreamTests'
```

The interaction check drives the sample's action handler with keyboard and
controller events. It exercises cancel, remap, pause, settings, resume, an
obsolete binding and interruption. Both remapped inputs exercise one refused
launch through the fixed-step handler. The lab owns its full primary arena
and restores that allowance for one retry before consuming the pending input.
Tick count, pose and observed sense must match an uninterrupted launch.
These are normalized input events, without physical devices or a window.

Two 1,800-tick physics replays compare every
pose, cell, pedestrian position and attention flag, with ten accepted launches
per run and bidirectional crossings. The second run lowers the scratch grant
before the launch at tick 180. Refusal must preserve launch eligibility,
velocity, direction, tick count, pedestrian position and observed sense.
The check restores the normal grant and retries that launch once before
comparing with the uninterrupted run. This exercises admission without
exhausting the solver arena.
The [box surface contract](../adr/0162-box-contact-surfaces.md) also has
separate fast-impact, friction, clone and retirement tests.

### Vehicle crossing under changing detail

The same windowless interaction check runs a [four-wheel vehicle](../../Samples/NativeWindow/VehicleCrossingCheck.swift)
twice for 480 steps at 60 Hz. The second run injects CPU pressure on
zero-based steps 30–119 and 240–319. Require exactly 310 detailed steps
against 480 in the reference. Compare every Jolt chassis transform,
entity cell, lane owner, transfer and drive decision exactly within the
same build. Require matching wheel transforms whenever detail returns.
The inputs exercise policy decisions without measuring real CPU pressure.

The 1,000 kg body drives along +Z with four supporting rays per tick.
Use a conservative 1.5 m half extent around the chassis for [linked
junctions](intersection.md#two-junctions-with-a-single-storage-lane).
The center must cross both 3 m and 14 m boundaries while the rear still
holds each permit. Require one transfer, less than 0.1 m lateral drift,
no entry into the blocked second junction and longitudinal speed below
0.15 m/s at the end of step 239. The second run restores the queued link
in memory then reopens at step 240. The same live body, seat-independent
vehicle ID and entity remain active. Finish in the third cell without
holding either permit.

Use `VehicleController.Wheel.localPose` after a successful controller
update. The result is relative to the chassis, in metres, with rotation
in XYZW order. Start the mesh with a +X axle and +Z travel direction.
Suspension length comes from the last wheel query. Airborne wheels extend
to rest length. The pose uses the current steering angle and accumulated
wheel spin. It needs no additional ray or world access. See
[ADR 0250](../adr/0250-wheel-presentation.md).

This case does not serialize a physics world, render a vehicle, or test a
physical controller, turns, grades or steering on changing surfaces.

### Coordinated vehicle batches

The windowless `--snapshot-interaction-check` also runs the dry route with
one and three cars in the same Jolt world. An upstream queue advances in
5 m slots, with 0.25 throttle on approach and braking before the assigned
slot. Only the permit holder can enter. The downstream gate stays blocked
for 240 ticks. Remove each vehicle after its rear clears the second exit.

The batched route uses `VehicleController.step` with a shared worker ceiling
and the full rigid scratch grant. It commits the prepared impulses and
advances the world once under the same lock. Do not step again for that
tick. On a grant refusal, restore capacity and retry with unchanged inputs.
Grip sampling can occur before refusal, so keep it pure. A solver failure
requires rebuilding the world. The caller serializes sampling through commit.

For an independently scheduled world step, use
`VehicleController.apply(_:in:seconds:frictionAtContact:lateralResistance:)`
to submit 1...32 distinct active chassis with distinct game IDs. This is a
per-call budget of four rays per car and at most 128 supporting contacts.
The caller owns membership, stable IDs, the surface snapshot and the
subsequent single world step. Serialize the entire operation. The grip
callback runs in ascending ID then wheel order and must have no side effects.
Read updated controllers from the original entry order after success.
Each batch rejects duplicate IDs and bodies, invalid contact results and
out-of-bounds cumulative impulses before publishing changes. Correct the
input and retry before stepping. See [ADR 0252](../adr/0252-vehicle-batches.md).

The reference applies the same inputs serially. The batch reverses submission
order. Require identical chassis and wheel poses, live and waiting IDs,
ownership, drive decisions and transfer events at every step. Each vehicle
must transfer and leave once in arrival order within 960 ticks. Require
four contacts per car per step, under 0.1 m lateral drift, at least 4 m
center separation along Z (1 m between conservative bounds), and at least
ten ticks with **all** cars moving forward faster than 0.5 m/s. The
`moving` column counts those simultaneous ticks. The check also rejects a
waiting vehicle reaching the first exit plane or a vehicle reaching the
second before it opens.

Require p95 below 10 ms for wheel evaluation, impulse submission and the
shared physics step. The timed interval excludes signals, trace construction
and comparison. `peak_scratch_bytes` reports the solver arena high-water
mark per world. Measure whole-process RSS separately, for example with
`/usr/bin/time -l .build/release/aegis-demo --snapshot-interaction-check`.
The queue positions are fixture rules for a straight approach. This does
not qualify a general following model, 32-car traffic density, presentation
or a rendering budget.

### Curb, grade and loss of input

Read `VehicleController.Wheel.contact` immediately after successful single
or batch application. It reports the world-space ray hit (metres and unit
normal), load in newtons, effective friction coefficient and slip in m/s
before impulses. Positive longitudinal slip means tread speed exceeds
relative forward speed. Positive lateral slip means motion to the right in
the steered contact plane. Read `suspensionLength` in metres. No extra
queries are needed. Rejected updates preserve the previous samples.
Airborne wheels clear contact. Restoring the 420-byte record preserves
suspension length and clears transient hits until the next successful update.

The headless `--snapshot-interaction-check` drives the same 1,000 kg car
at 60 Hz for 600 ticks over a 6 cm step and 5% grade. Throttle is 0.55
for 220 ticks on dry ground. Require Z above 11 m at 5 to 11 m/s. Steer
at 0.55 for 42 ticks on dry (1) or low-grip (0.25) ground, then disconnect
input for full braking. Require the forward vector's X component above
0.04 after steering. Accumulate 3D chassis travel from brake onset until
the end. Require less than 20 m, over 0.25 m extra travel on low grip
and speed below 0.15 m/s throughout the final 30 ticks.

Require at least two supporting rays each tick, chassis up Y above 0.94,
suspension length 0.15 to 0.5 m and absolute longitudinal and lateral slip
below 12 and 5 m/s respectively. Repeat both runs with identical motion,
contacts and lengths. Require identical dry approaches. Apply the same
10 ms p95 interval as above, under 4 MiB peak solver scratch and under
128 MiB externally measured process peak RSS for the release check.
The wet case models reduced grip only. Raycast wheels sample the top of
the step and cannot establish sidewall impact or real tyre accuracy.

### Parked driver handoff

Run `--snapshot-interaction-check` on the same release build. After 120
settling steps on the crossing car, the `Vehicle seats` line requires 32
cycles alternating left and right. A 10 cm wall blocks entry even when
the outside capsule is clear. Remove the wall, enter and advance the car
one tick with disconnected input. Reinsert the wall. Require a refused
exit and unload, then a successful exit on the other side with the same
character handle. Reject stale entry after the final unload.

The p95 limit is 10 ms per cycle including wall creation and removal,
queries, controller replacement and the physics tick. Retain the release
process RSS limit above. See [ADR 0253](../adr/0253-vehicle-seats.md) for
ownership, coordinate conventions and collision limits.

### Fresh-process vehicle restart

The same dry crossing supports a separate fixed-tick restart check.
Use a new child directory in disposable storage.

```sh
demo=.build/release/aegis-demo
work="$(mktemp -d)"
"$demo" --snapshot-interaction-check --record-vehicle "$work/slot" > "$work/reference.json" &&
"$demo" --snapshot-interaction-check --restore-vehicle "$work/slot" > "$work/resumed.json"
python3 -B Scripts/test-demo-arguments.py "$demo" -k snapshot_interaction_vehicle_restart
```

Recording saves at the end of tick 105 while vehicle 42 is braking inside
the connector. It then continues uninterrupted. The reader creates a new
world, restores the queued lane owner and moving box, and runs only ticks
106–480. Both commands emit those 375 ticks as JSON. Each frame contains
the world-space chassis followed by four chassis-local hubs in mount order.
Require position differences at most 1 mm, XYZW component-vector distance
at most 0.0001 and identical cells, drive decisions and reservation owner.
Drive resumes on tick 241 and the rear releases the lane on tick 354.
Reject existing record destinations, truncated storage and an incorrect
vehicle ID even with a recomputed outer checksum. Retry from the intact slot.

#### Vehicle record v1

After stepping the world, use `bodyMotion(of:)` and
`VehicleController.checkpoint(motion:vehicleID:configurationID:tick:)`
under the same serial owner. A game must change its configuration ID when
the authored chassis geometry, mass, surface, physical frame, route or
controller configuration changes. Store the motion and [linked junction
record](intersection.md#restart-with-a-reserved-connector) together in one
[checksummed slot](sector-checkpoint.md). The fixture concatenates the
420-byte vehicle record and link record in that order.

Call `restoring(_:vehicleID:configurationID:tick:)` on the matching
controller template. Validate route membership and both gates before
using `createDynamicBox(restoring:halfExtent:mass:surface:)` with the
authored box. Bind the new handle to the original game identity, then
publish the world. Do not reuse a handle from the old world. Decoding
alone does not create or move a physics body.

All numbers are big-endian. Floats use IEEE 754 binary32 except the
binary64 wheel phase.

| Offset | Bytes | Contents |
| --- | ---: | --- |
| 0 | 32 | ASCII `AEGVEH01`, then UInt64 vehicle ID, configuration ID and completed tick |
| 32 | 256 | Four wheel configurations in mount order, each with 16 floats |
| 288 | 52 | XYZ position, XYZW quaternion, linear and angular XYZ velocities |
| 340 | 80 | Four rows of suspension length, steer radians, angular speed and spin phase |

The configuration rows contain mount XYZ, rest length, spring rate,
damping, maximum load, friction, radius, inertia, drive torque, brake
torque, slip stiffness, maximum steer radians, steers and driven flags.
The flags are 0 or 1. The template must match byte for byte. The local
motion path accepts finite position components within 100,000 m, squared
quaternion length 0.998–1.002 and speeds up to Jolt's default dynamic-body
limits: 500 m/s and approximately 47.124 rad/s.
The motion record permits up to four float representable steps above those
limits for Jolt clamp rounding. Restoration retains the saved velocity bits
and reinstates the default limits before the body enters the world. Inputs
outside that bounded allowance are rejected; this is not a general guarantee
for arbitrary physics states or future Jolt versions.
Wheel travel and steering must fit the wheel, absolute angular speed
cannot exceed 2,000 rad/s and phase stays within ±π. These are local
record limits. The game retains its own world origin.

The check covers one unconstrained raycast chassis on a stationary floor.
It omits solver caches, sleeping, other actors, constraints, contact events
and cross-version replay. No physical display or general persistence claim
follows. See [ADR 0251](../adr/0251-vehicle-restart.md).

### Offscreen box comparison

The Metal check uses the same snapshot builder with sphere rotation held fixed.
At 640×360, the scan and indexed images agreed before and after the launch.
An old index fell back to the scan. After 30 steps, 2,859 pixels changed on
the box side of the image. AppKit draws the overlay separately. Offscreen
AppKit tests cover selected labels, activation, resizing, overflow scrolling,
high contrast, large text and teardown.

## Local measurements

These development measurements used a 32 GiB Apple M1 Max with macOS 27.0.1
(26A434) and Swift 6.4 in the working tree based on `a87ae00`. They are
synthetic, windowless checks. The [camera index](../adr/0165-snapshot-camera-index.md)
comparison runs two 1280×720 views, five warm-up rounds and 30 measured
rounds per size. Full submission, the scan and the index rotate order. The
benchmark checks byte-for-byte image equality and the actual path used for
both views. All three sizes used one draw per view after culling.

| Instances | Visible per view | Build (ms) | Index and source bytes | CPU encode p95 scan / index (ms) | GPU p95 scan / index (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1,024 | 18 | 0.4121 | 327,584 | 0.0917 / 0.0369 | 0.1461 / 0.1409 |
| 4,096 | 84 | 1.5292 | 1,310,624 | 0.2755 / 0.0593 | 0.2146 / 0.1556 |
| 16,384 | 364 | 6.8422 | 5,242,784 | 0.9860 / 0.1385 | 0.1734 / 0.3168 |

At 16,384 instances the earlier standalone scan measured 1.0016 ms CPU
encode p95. The matched comparison above reuses the same immutable array.
The one-time build is excluded from encode time. Reconstructing equal arrays
can add a linear comparison. GPU p95 increased at the largest size. The
CPU result alone does not establish a general frame-rate improvement.
A repeat with the final release build measured 0.9426 ms scan and 0.1395 ms
indexed CPU encode p95 at 16,384 instances, with a 6.6694 ms build. GPU p95
was 0.4055 ms scan and 0.2273 ms indexed on that run. The GPU difference
changed direction across runs.

The [entity test](../../Tests/Unit/EntitySimulationTests.swift) measures
a fixed tick, one cell transfer, deferred destruction and one replacement
spawn. It uses 20 warm-ups and 100 measured iterations. Registered counts
include dormant entities in an unselected cell.

| Registered | Selected | CPU p95 (ms) | CPU p99 (ms) |
| ---: | ---: | ---: | ---: |
| 128 | 128 | 0.008916 | 0.008959 |
| 10,000 | 128 | 0.011459 | 0.021042 |
| 10,000 | 1,024 | 0.077250 | 0.086250 |

## Verification scope

On the final working tree, the three Swift test bundles passed 354 Core,
28 Physics and 397 rendering and platform tests. The run enabled
`AEGIS_TEST_WARMED_LIFECYCLE=1`, `AEGIS_TEST_MEASURED_PRESSURE=1` and
`AEGIS_TEST_NATIVE_PROBE=1`. Four warm-ups and 32 measured sessions retired
64 submissions and ended with zero live resources and target reservations.
The release build and 22 demo checks passed with `--with-metal --full-replay`.
The streamed sector replay used 3,600 warm-up and 10,800 measured input steps.
The separate world crossing check reported zero changed pixels at a same-pose
origin shift. The streaming check visited 50 sectors and ended at zero
resident bytes. The clean-room candidate used a local package dependency.
Its synthetic reports identify the checkout's parent commit. The working-tree
changes have no independent game pin.

The source and test changes in this run cover 27 files. The SHA-256
of their concatenated records is
`2f002d6214c05e657d6711446ea9b5fd3417b177e23874680ad143db3f94ac84`. Each record
is the UTF-8 repository-relative path, a zero byte and the raw SHA-256 of
the file. Sort paths by name and include changed or new files under Sources,
Benchmarks, Samples, Tests and Scripts plus Package.swift relative to
`a87ae00017d2dbefa6059305785e2ae833e1b842`. This identifies the local test
inputs independently of subsequent documentation edits.

## Remaining qualification

The [simulation store](../adr/0163-active-cell-simulation-ticks.md) validates
its own changes. A game still coordinates authoritative physics, stream and
navigation state. The [stream](../adr/0167-deferred-sector-queue-admission.md)
requires another update while deliveries are deferred. A failed loader still
needs an explicit retry. No production game data or consumer pin changed.

[Input](../adr/0164-native-scene-input.md) and [menus](../adr/0166-snapshot-interaction.md)
need a visible review on a physical keyboard and controller, including
input-to-display latency and disconnect/reconnect. VoiceOver and narration
checks are excluded by owner direction. Level 3 requires a separately pinned
game using the interfaces, frozen acceptance budgets, three warmed physical
runs under the [current-device contract](physical-mac-performance-capture.md)
for the claimed profile, and a reviewed [qualification record](capability-qualification-v1.md).
The sample does not establish displayed cadence, vehicle or dense-contact
quality, representative streaming hitches, production UI or a qualified SDK.

## Additional experimental paths

PhysicsWorld.createSphere accepts radii from 0.05 through 1,000 in world
units and shares the body budget with boxes. PhysicsWorldTests exercises
a curved sweep, fast wall contact, cloning and invalid radii. The snapshot
input queue drops only consecutive identical axis samples during normal
operation. A changed value or intervening event breaks that sequence.
Caption and hint updates preserve menu scroll while selection stays fixed.

The separate street lab supports opt-in adaptive exposure sampling.

```sh
AEGIS_ADAPTIVE_METER=1 .build/release/aegis-demo --auto-exposure --window-smoke
```

Low Power Mode, serious or critical thermal state, or Metal allocation
at 87.5% of the recommended working set caps the grid at 16×16. An
unknown working set skips that signal. After 60 consecutive healthy
sampling attempts the cap returns to 32×32. The same shared buffer
remains allocated. This changes GPU work and CPU readback processing,
without reclaiming residency or altering resolution. The thresholds are
experimental. Validate exposure stability on varied scenes before adoption.

### Serial resolution feedback

Run `.build/release/aegis-demo --snapshot-interaction-metal-check --adaptive-resolution`
on a Metal device. This separate offscreen check keeps a 640×360 sRGB
destination while the HDR scene changes size. The deliberately tiny
0.000001 ms budget forces transitions using real GPU intervals including
the readback. Expect four intervals per downshift to 480×270 and 320×180
on supported devices, nonuniform images, different outputs at successive
scales and byte-identical native recovery for the fixed snapshot. Devices
without spatial support exercise the native path only.

The check also abandons a pending frame, fills the 32 MiB shared ledger
to deny resize and scaler allocation, retries a resize to 320×180, steps
the simulation and resets the view. The ledger must return to its starting
renderer charge. See [ADR 0258](../adr/0258-adaptive-snapshot-resolution.md)
for usage and exclusions. No window or fresh presentation is measured.

### Paired 4K boarding frames

Run `.build/release/aegis-demo --snapshot-interaction-metal-check --adaptive-resolution --4k-offscreen`
on a MetalFX spatial device. This opt-in comparison uses the keyboard door
replay from 12 ticks before the first driving tick through 11 ticks after it.
It cuts to the cabin at handoff. Each pair uses one immutable snapshot and
the same HDR renderer and tone map. Rendering order alternates. The GPU
interval excludes the separate readback command and CPU image comparison.

The test uses a 512 MiB ledger for renderer resources, internal targets,
output and readback. It requires zero outstanding leases after teardown.
The forced 0.000001 ms budget exercises a 75% per-axis minimum. Each
12-frame sequence must start with four byte-exact native pairs and then
hold 2880×1620 input for eight frames at 3840×2160 output. Reject consecutive
identical adaptive outputs. For **each** spatial pair require nonzero
difference, mean absolute RGB error at most 3 in 8-bit output code values
and at most 2% of pixels with any RGB difference above 32. These are
regression limits for this route, not a perceptual quality score.

GPU quantiles cover only the 16 paired spatial frames and their native
references. They include cold transitions. This is a short serial test
with forced load decisions. It measures neither sustained adaptation nor
physical presentation. No generic device fallback is scored as a spatial pass.

### Reconstructed 4K input sizes

Append `--tiers` to the paired 4K command for two independent runs of the
same 24 pairs. Both use the per-frame error, distinct output, retirement
and 512 MiB limits above. Run first at 2560×1440, then at 1920×1080. A
1,000 ms test budget and fewer than 30 frames keep each starting tier
through the cut. Any unexpected input size or native fallback fails the
comparison. On the first spatial frame per tier the command also resolves
a separate sample pair. The test compares every output row against the
ordinary offscreen destination. That frame includes the extra GPU work
in its reported duration. Use this to screen the route before considering a visual
floor. The comparison alone cannot authorize either tier for a game.

For an opt-in 3840×2160 view pass
`profile: .reconstructed4K(initial: .quality)` or
`profile: .reconstructed4K(initial: .balanced)` to `NativeAdaptiveScene`
or `AdaptiveSceneResolution`. Check the actual submission mode and sizes.
See [ADR 0258](../adr/0258-adaptive-snapshot-resolution.md) for switching
and fallback. The physical recorder still requires independent timestamps,
visual samples and joined presentation evidence.

### Recovering a denied 4K tier change

To exercise the pressure veto and recovery on the boarding scene, run
`.build/release/aegis-demo --snapshot-interaction-metal-check --adaptive-resolution --4k-offscreen --pressure-gate`.
This uses a synthetic pressure policy and validates fast GPU samples while
the balanced tier is held under warning. After 29 fast samples at normal
pressure, a missing decision breaks recovery. Restoring quality requires
30 new fast samples with a fresh normal decision.
It does not measure operating-system pressure or physical presentation.

The companion `--pressure-monitor` option uses the native pressure monitor
and the renderer's shared ledger. A temporary reservation raises the ledger
above the lab warning threshold. The check requires that signal alone to
explain the warning, then releases the reservation and samples recovery.
Its thresholds are specific to this test and do not simulate OS pressure.

The separate `--pressure-device` option holds the ledger constant and retains
a 16 MiB shared Metal buffer. Relative to the balanced-tier device allocation
baseline, its low, warning and critical thresholds are 4, 8 and 12 MiB. The
check requires the Metal allocation signal alone to reach critical, holds the
balanced tier through 32 draws, releases the buffer, and allows at most two
seconds to return to or below low water before recovering to quality. It verifies
zero outstanding ledger leases after teardown. These are controlled test
thresholds, not operating-system pressure or physical presentation evidence.

Run the release lab offscreen on a MetalFX spatial device.

```sh
.build/release/aegis-demo --snapshot-interaction-metal-check --adaptive-resolution --4k-offscreen --pressure
```

The lab freezes a cabin snapshot and tests both transition directions.
It forces the four-slow or thirty-fast sample streak using 0.000001 ms
or 1000 ms thresholds and waits for the five-second dwell. A temporary
reservation leaves 70 MiB of a 512 MiB ledger free. The attempted
replacement must fail, preserve byte-identical output at the prior tier
and release its partial charges. After releasing the reservation, a new
streak and dwell must yield the other tier and a different image. Both
runs require zero outstanding leases at teardown.

This exercises ledger denial. It does not induce OS memory pressure,
measure sustained frame rate or present a drawable. Only the test waits
for GPU completion and dwell. The interactive renderer continues drawing.

### Overlapping 4K submissions

Append `--overlap` to the paired 4K command. After the serial comparison
drains, the lab replays the same snapshots in 12 pairs. Each pair uses
two distinct outputs and a shared event that opens only after both frames
have been submitted. Both must still be pending before release. The lab
compares all 24 full BGRA image digests against the corresponding serial
results, including the cut and both resolution transitions.

This second phase has a separate 640 MiB ledger limit and requires zero
outstanding leases at teardown. It includes the renderer, double-buffered
native and spatial targets, both outputs and a shared readback buffer.
Opaque driver and MetalFX costs are outside this estimate. The event wait
artificially delays work. Only the serial phase reports GPU timings.
Overlapping submissions do not prove simultaneous GPU execution, a speedup
or any fresh presentations.

### Interactive adaptive driving

Run `.build/release/aegis-demo --snapshot-interaction-lab --drive --doors --adaptive-resolution`
in an unlocked graphical session. This opens the native lab and takes focus.
The exact flag sequence selects the same door, driving, keyboard, controller
and menu logic with a 60 Hz presentation request, 16.67 ms GPU budget,
two submission slots and a 75% minimum per axis. The sample uses a 768 MiB
shared ledger for planned renderer and target charges. Driver allocations,
drawable storage and MetalFX scratch are separate. Use a drawable no larger
than 4096 per axis and 8,388,608 total pixels. Reduce the window size if the
host reports a target allocation failure.

Check the outside view, enter the car and toggle the cabin camera with
**C** or **LB** while driving with the door closed. Open the pause menu
and check selection, text and focus through resize. The host resets GPU
feedback on the camera switch and draws the overlay outside the HDR scene.
No resolution change is expected solely because a slow CPU tick occurs.
The existing lab invocation without the flag keeps its scheduled renderer
and adaptive cadence. See [ADR 0258](../adr/0258-adaptive-snapshot-resolution.md)
for the public entry point and accounting limits.

### Exact 4K window on the main screen

From the engine root, build with `swift build -c release -j 2`. Check the
current main screen without ordering a window or requesting a drawable.

```sh
.build/release/aegis-demo --snapshot-interaction-lab --drive --doors --adaptive-resolution --4k --preflight
```

The preflight prints a bounded JSON inventory of the current mode and any
desktop-usable 3840 × 2160 modes at 60 Hz or higher. Mode enumeration is
read-only; the command never changes display settings. If a qualifying mode is
available but inactive, preflight exits before creating its hidden view or a
capture window. If its bounded inventory is incomplete and no candidate was
found, availability is reported as unknown. If the current mode qualifies, the
hidden view must report 3840 × 2160 backing pixels, with both active refresh
and advertised maximum at 60 or higher. Mode availability is not presentation
evidence. A missing mode, scaled desktop with different backing dimensions, or
unavailable MetalFX spatial scaler fails admission. Use the ordinary windowed
route above if this configuration is unavailable.

When ready for a visible, screen-sized window, run the same command
without `--preflight`. Click the window if needed for keyboard focus.
Use **Command-W** to close. If the display binding changes, the host
reports an interruption and closes. Repeat preflight before restarting.
No display settings change. The menu bar,
Dock and other windows can still obstruct the view. This route starts at
2560 × 1440 internal resolution and requests spatial reconstruction to
3840 × 2160. The existing policy can change tiers or fall back to native.

Append `--pressure-live` to the 4K command to sample host memory pressure
once per second. The lab uses its 768 MiB shared ledger with 512, 640 and
736 MiB low, warning and critical thresholds. Recovery requires three
samples and a five-second cooldown. The monitor uses ledger and OS pressure
signals, without device allocation readings. Until the first OS pressure
event arrives, or if telemetry becomes stale, quality increases remain
blocked. The initial quality tier is unchanged. Host shutdown cancels the
sampler. This experimental mode does not establish physical performance.
Run `aegis-demo --snapshot-interaction-lab --pressure-live-check` to
validate shared-ledger setup without opening a window. This starts and stops
the monitor and sampler without waiting for a pressure reading.

The lab does not automatically record a physical run. A hidden view size
and the offscreen tier checks provide no fresh-frame, sustained cadence
or visual acceptance evidence. Follow the [physical capture protocol](physical-mac-performance-capture.md)
for independent consumer runs.
