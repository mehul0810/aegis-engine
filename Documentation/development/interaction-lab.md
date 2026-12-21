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
