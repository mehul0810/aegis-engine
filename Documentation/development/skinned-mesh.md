# Skinned mesh authoring pack

`SkinnedMeshPack.read(from:limits:)` loads one local, data-only rig, mesh
and clip. `decode(_:limits:)` accepts the same UTF-8 JSON bytes. The
[original bundled fixture](../../Sources/Assets/Scenes/rig-lab-v1.json)
runs through the rig lab and the native SDR and HDR-resolved validation.

| Field | Version 1 value |
| --- | --- |
| `version` | `1` |
| `skeletonID` | Game-assigned unsigned 64-bit layout and bind-pose ID |
| `mesh` | Base64 of a [validated static mesh pack](static-mesh.md), JSON V1–V8 or versioned binary |
| `joints` | Ordered objects with unique unsigned 32-bit `id`, optional earlier `parent` index, and `rest` transform row |
| `influences` | One object per mesh vertex, each with four `joints` indices and four `weights` |
| `clip` | `duration` in seconds and `tracks`. Each track has a unique `joint` index and `keys` of `time` and `local` transform rows. |

A transform row holds translation XYZ in metres, rotation XYZW as a unit
quaternion, and positive scale XYZ. Joint indices refer to order in the
joint table. Key times increase strictly within each track and lie between
zero and the clip duration. Untracked joints keep their rest transforms.
The format derives inverse binds from the global rest pose, so mesh
vertices must be expressed in that bind space.

The normal lab profile caps the file at 2 MiB, the joint table at 256,
the clip at 4,096 keyframes, and JSON structural tokens at 100,000. The
caller can set its own `Limits`. Both JSON layers have a depth limit of
16, the nested static pack keeps its existing byte and mesh limits, and
joint indices have an unsigned 16-bit representation. The loader rejects
a final symlink or non-regular file. There are no external resource
references, decompression, script hooks, or network reads.

### Fine-detail triangle validation

For an approved high-density rig, pass `trianglePolicy: .fineDetail` to the
five-argument `SkinnedMeshPack.Limits` initializer. Use the same limits for
reading and writing. The choice belongs to the caller. No serialized field
can opt in. Both preset profiles and the original initializers stay strict.

This option applies to the embedded multi-material JSON mesh versions 5–8
and `AEGMSHBN` versions 1–4 inside skinned pack versions 1 and 2. The writer
embeds binary geometry. JSON versions 1–4 retain standard geometry checks.
Standalone static pack readers and writers retain the standard threshold.

With coordinates in metres, let L² be the squared longest edge. Fine detail
requires L² ≥ 1e-10 and squared cross product > (L²)² × 1e-12, evaluated
in double precision. Index, position, material, rig and resource limits still
apply. A successful decode establishes no visual or anatomical quality.

### Optional body in version 2

Use `SkinnedMeshPack.encode(binding:clip:body:limits:)` to include a
[validated body](#diagnostic-body-measurements) from the same ordered
skeleton. The existing encoder still emits V1. The reader returns
`asset.body == nil` for V1 and requires a body for V2. A file labelled V1
with a body object fails. Consumers that require physical definitions
should check for a body explicitly and retain the previous asset until
both the generic loader and their own route checks pass.

V2 retains the V1 fields and adds a required `body` object. Use the
engine writer for this profile. Its `version` is 1, `skeletonID` matches
the outer pack, and `layoutSHA256` is the lowercase SHA-256 of the ordered
joint records encoded with Swift JSONEncoder sorted keys. This detects a
stale joint table. It covers only that table and depends on the encoder's
number representation. The digest cannot authenticate a file.

| Body field | Meaning |
| --- | --- |
| `source`, `referenceID` | `authored` without an ID or `measured` with an unsigned 64-bit reference in the game's own catalog |
| `kilograms` | Total mass checked against the contributing segments |
| `segments` | Joint ID, kilograms and XYZ centre in local metres as `jointID`, `kilograms`, `localCenter` |
| `landmarks` | `id`, `jointID`, `localPoint` in metres and unit `localAxis` |
| `jointLimits` | Zero or more [limits](#coupled-joint-limits) with `jointID`, `localAxis`, `twistRadians` pair, `maximumSwingRadians`, `coupled`, `parentRatio`, `toleranceRadians`. Set both coupling numbers to zero when disabled. |

Each table is limited to 256 entries. V2 accepts at most 256 joints and
4,096 keys even with larger caller limits. The writer and reader sample
the whole bound body at every distinct authored key time. The writer
also checks its emitted bytes before returning them. This does not
certify interpolation, retargeting or procedural motion. Check each
final pose with `body.sample(_:)` before using it.

Use the returned `binding.mesh` in a `SceneMeshResourceTable`. Pass the
binding through `StreetMeshSkin` and sample `asset.clip` for the initial
and later frames of a `NativeStreetScene.SkinnedFrame`. The game owns clip
time and reset. The rig lab demonstrates the public API.

To correct an existing two-segment pose toward a local-space target, use
[`TwoBoneReach.solve`](../../Sources/Core/TwoBoneReach.swift). It keeps the
root and segment lengths, uses a caller-supplied bend direction,
and clamps targets outside the chain's reach. A parallel bend direction falls
back to the original joint. The caller supplies terrain contacts
and applies the resulting joint positions to its own deformation path.

For contact with a circular rail, use
[`RingContactSurface`](../../Sources/Core/RingContactSurface.swift).
A rail of radius 0.2 m with an 18 mm tube can supply a pad target as follows.

```swift
if let rail = RingContactSurface(radius: 0.2, tubeRadius: 0.018,
                                 axis: [0, 0, 1], radialReference: [1, 0, 0]),
   let pad = rail.contact(arcMeters: 0.02, sectionRadians: .pi / 2) {
    let padCenter = pad.position + pad.normal * 0.008
    // Transform this center from rail coordinates to the rig before reaching.
}
```

Use `rail.unwrappedPad(arcMeters:sectionRadians:radius:releaseAt:)` to
release a pad. Start with the boundary equal to its section angle.
After the release boundary passes that pad, its center follows a straight
tangent for the remaining arc length at the pad center radius. Keep both
angles in [−π, π] and their difference within half a turn. If the pad
center reaches or crosses the axis, the query returns `nil`. This local
construction does not test other objects or the far side of the rail.
The hand owns the timing, withdrawal and conditions for reversing.

The [driving example](interaction-lab.md#replay-and-inspect) measures
contact after rotating the rail. See [ADR 0254](../adr/0254-ring-contact-surface.md)
for the geometric limits.

[`MonotoneCubic.sample`](../../Sources/Core/MonotoneCubic.swift) is a separate
position-key helper for uniformly spaced samples. Supply the neighboring keys
and a segment progress in 0...1. It preserves the segment endpoints and bounds,
and adjacent segments with shared keys have the same first derivative. Nonfinite
keys and invalid progress are rejected. The caller owns key selection, wrapping,
and playback timing. `SkeletalClip` continues to interpolate its own tracks.

    swift run -c release aegis-demo --rig-clip-check

This is an engine-specific authoring format. Direct glTF skin and animation
import, Blender integration, clip libraries and production asset profiling
remain open.

## Diagnostic locomotion

Use the existing lab with its original, procedural 16-joint mannequin.
Run these from the engine checkout on a Mac with Metal.

    swift build -c release -j 2
    .build/release/aegis-demo --rig-lab --locomotion --curb
    .build/release/aegis-demo --rig-clip-check --locomotion
    .build/release/aegis-demo --rig-clip-check --locomotion --curb --slow
    .build/release/aegis-demo --rig-clip-check --locomotion --curb --warm

The window follows one sequence and holds the last pose. E pauses or
resumes, R resets and Esc closes the window. The separate
`--rig-lab --locomotion --window-smoke` uses the short background
presentation probe. Only a positive drawable callback is presentation
evidence. The legacy arm mode and its controls remain available without
`--locomotion`.

The offscreen check drives the same native scene session at 60 Hz for 480
fixed ticks. `--slow` samples an additional half tick on a disposable copy.
Compare the SHA-256 of the 481 accepted joint-matrix arrays on the same
build and hardware. `--curb` adds a 10 cm step and right-palm reach,
hold and release. `--warm` changes the local light. For a raw frame stream,
pipe the check with `--frames` to a BGRA consumer at 640 × 360, 60 fps.
The JSON report moves to stderr in that mode. The check exits nonzero
if a measured limit fails.

The route uses four original clips with 780 keys. The controller supplies
local travel, heading and explicit contact intervals. The sole checks
sample heel, centre and toe against fixed plants with 2 mm tolerance.
The palm tolerance is 3 mm over at least 30 ticks. The check compares
Metal deformation with CPU positions every 24 ticks, including reset and
end poses. Position tolerance is 0.1 mm and unit and orthogonality errors
must stay within 0.002. Each three-slot deformation buffer set has a 2 MiB
logical limit. The offscreen comparison uses a separate probe. CPU p95/p99
limits are 3/8 ms for the scene update. Serial GPU draw and readback p95
must stay within 33.34 ms. The explicit Metal test also compares the
mannequin against the empty stage under both lights.

Use `skin.withResidencyBudget(ledger)` when constructing the renderer to
share its deformation charges with other resource owners. Pass the returned
`StreetMeshSkin` to the renderer or native scene. The original value keeps
its previous choice. This option is independent of the mesh table upload
budget. Each pass reserves these payload estimates before Metal allocation.

- Resident bytes cover 88 bytes per source vertex plus, for each slot,
  64 bytes per joint and 64 bytes per output vertex. The entire set stays
  charged while any of its buffers survives, including command references.
- Staging reserves another 88 bytes per source vertex during initialization
  for all four upload arrays. Rejection releases any earlier admission.

The locomotion lab shares one ledger across the renderer and the independent replay
probe. The limits are 4 MiB resident, 2 MiB staging, 6 MiB combined and
three simultaneous leases. `residentSkinBytes` must include both sets in
replay. `peakSkinBytes` includes the second upload. The snapshot route
charges its one-slot bake to the existing session ledger. These estimates
exclude driver alignment, pipeline compilation, CPU pose evaluation and
source asset storage. They cannot establish physical memory pressure.

    python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal DemoArgumentsTest.test_rig_locomotion_at_matching_ticks_and_lighting

Use [SkeletalClipPlayer](../../Sources/Core/SkeletalClip.swift) for a
bounded set with matching bind transforms. `play` takes a clip index and
fade duration. An interrupt starts at the last published pose. A zero
duration resets immediately. `advance(seconds:)` rejects invalid time
without changing that pose. Supply the resulting pose to
[Skeleton.fitting](../../Sources/Core/TwoBoneReach.swift) with a wrist or
ankle index, skeleton-space target and bend direction. The tip and all
its ancestors must have unit scale. An unreachable target can clamp.
Check the reached point before accepting a plant.

The experimental `SkeletalClipPlayer.checkpoint` and `restoreCheckpoint`
persist the sampled clip, wrap mode and any in-progress fade, including its
frozen source pose. Supply the same nonzero game content ID and completed tick
on both calls, and explicit `SkeletalPlaybackCheckpointBudget` limits for
record bytes, joints, clips, keyframes and joint visits used to identify the
rig and clip set. The maximum record is 64 KiB. A changed rig, clip order or
key is rejected even if the caller reuses the content ID. Restore validates
the complete record before changing the player; its checksum detects accidental
corruption but does not authenticate untrusted data. These operations traverse
the admitted animation data and belong outside the frame loop.
The joint-visit budget must cover `jointCount × (clipCount + 1)`. A record is
122 bytes without a fade and `122 + 40 × jointCount` bytes during a fade.
Use the same engine revision for exact replay. Rotation-only keys and fades
now preserve identical local offsets exactly. Older checkpoints retain
the previously frozen offsets, including any rounding in them, until the
fade completes. A rigid fit can reject such a pose. Keep the last good
hand pose and retry on the next valid animation sample.

Playback state does not include the game controller, root motion, contacts,
events, physics, meshes or renderer history. The game must save those owners
at the same tick and reset or restore temporal render history separately. This
checkpoint requires finite global transforms; it is not a general animation
graph or a production qualification. The offscreen locomotion check exercises
a mid-transition player and skinning palette, not physical presentation.

The example is a single diagnostic figure with authored contacts. Arbitrary
terrain, impact recovery, motion matching, facial animation, crowd capacity
and production human rendering remain open.

### Start, turn, stop and lateral transfer

Add one of these courses after `--locomotion` or its optional
`--walk-pack FILE`. Both entry points accept `--fixed` for a stationary
camera and `--slow` for half-speed playback.

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --curb
    .build/release/aegis-demo --rig-clip-check --locomotion --course ramp --fixed
    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --slow

These courses extend the route to 576 ticks and six clips with 1,170 keys.
After the initial transfer, a 0.72 m walk cycle uses the controller's
accepted forward distance. The authored controller eases to a stop before
a 90-degree pivot. On these extended courses the head begins turning
16 ticks before the feet and leads by 0.20 radians at the pivot. The lead
fades over 32 ticks. Replay checks head direction in the composed pose,
limits the anticipatory step to 0.020 radians and checks final alignment
within 0.005 radians. A second settling clip precedes contact, release and
a 0.24 m sidestep. Each stance latches all 16 bottom-ring vertices and
the point below the ankle. Check all 12 stances. The ramp is a planar
8 percent grade. The stairs rise 10 cm at 0.90 and 1.26 m. Only the level
course accepts an optional single curb.

The vertical handle, horizontal rail and supported box use authored palm
frames. Hold positions must stay within 3 mm and orientations within
0.001 radians. The box checks both hands. At tick 384 the replay displaces
the last target 3 m upwards on a copy of the hold input. The fit must fail
as a whole. Retrying the original targets must reproduce every joint and
the rendered frame exactly. `recoveredContacts` counts the restored markers
(one for the handle or rail, two for the box). The demo uses simplified rigid
hands and scripted support geometry by default. The default checks exclude fingers,
grasp forces, body collisions, arbitrary terrain or freely navigated steps.

### Rotating handle and finger contact

Build the release demo and run the optional level-course grip on a Metal Mac.
The same configuration works with `--rig-lab` for interactive playback.

```sh
demo=.build/release/aegis-demo
"$demo" --rig-clip-check --locomotion --course level --grip small --study
"$demo" --rig-clip-check --locomotion --course level --grip large --study --slow --fixed
"$demo" --rig-clip-check --locomotion --course level --grip large --photo 394 0 0 1 --study > hand.png
python3 Scripts/test-demo-arguments.py "$demo" --with-metal -k test_rig_rotating_grip
```

Place `--grip small` or `--grip large` immediately after `--course level`.
It requires `--study` and reserves the last eight joint slots for four
two-link fingers. It excludes facial performance, secondary motion, long
legs, social, reaction, portrait, history and dual-quaternion modes.
The fixture varies finger lengths, radii and spacing by ±5% and retains
a rigid opposed thumb. Photo mode orbits the bar in this configuration.
The normal camera still follows the route.

At mesh construction, the grip study checks three hidden edges. The
thumb root must sit inside the palm, the sleeve end inside the cuff
and the upper cuff edge inside the sleeve. Each rim vertex must lie
at least 1 mm behind the surrounding strip's face planes. Each pair
shares one rigid bone. This check does not cover the moving wrist
between hand and cuff. Compare photos at ticks 370, 394 and 430,
with yaw 0 and 35 degrees, to inspect the open hand, hold and release.

### Shaping the hand before contact

Use [`SkeletalBody.curlingDigits`](../../Sources/Core/DigitContact.swift)
when starting from an animation sample. One call shapes up to five
separate chains rooted at the same palm. A digit has two or three
joints. Supply the stable ID of the last joint and the angles in order
from knuckle to tip. The count determines how far to trace the chain
back to the palm.

```swift
guard let rest = SkeletalBody.DigitCurl(
    tipJointID: tipID, bendAxis: [0,0,1], bendsRadians: [-0.2,-0.39,-0.16],
    spreadAxis: [1,0,0], spreadRadians: 0.04, weight: easeIn
), let hand = body.curlingDigits(animation, palmJointID: palmID, curls: [rest])
else { return lastGoodPose }
```

Choose perpendicular unit axes in the palm's rest frame. The base
turns by the spread angle after its bend. The other joints inherit
that turn. A thumb can use a separate pair of axes. A bend is limited
to ±π/2 and the base spread to ±π/4 radians. These are operation
bounds. Set narrower [rig limits](../../Sources/Core/SkeletalJointLimit.swift)
and coupling where needed.

Each target starts from the original joint rotations. Weight 0 uses
the animation, weight 1 uses the entire shape and a fraction blends
each local rotation. Start each tick from the current clip. The body
must accept the source, full target and blended sample. The selected
links must keep their exact rest offsets. On rejection, preserve the
last accepted pose. Check actual mesh clearance on the intended hand
and blend out the free shape before a measured grasp. The grip lab
uses this path to relax the four free fingers and point with one digit
before reaching. Prop positions and timing stay with the caller.

### Closing on the prop

Fit the palm with [landmark contacts](#one-or-two-simultaneous-contacts).
For each digit, construct a [Skeleton.DigitContact](../../Sources/Core/DigitContact.swift)
using the distal joint index and a pad point in that joint's frame.
Convert the object's contact anchor and preferred bend direction into
the fitted palm frame. Pass one to five contacts sharing that palm to
`Skeleton.fittingDigits(_:palm:contacts:toleranceMetres:)`. It uses one
analytic two-link solve per digit on rigs up to 256 joints. Both links
must retain their rest translations and unit scales. The palm and its
ancestors must have unit scale. The two angle limits bound departures
from the proximal and distal rest rotations in radians. A duplicated
chain, excessive angle or unreachable pad outside tolerance rejects the
whole proposal. The caller owns timing, target lifetime and release.

For independent finger timing, use
`Skeleton.blendingDigits(_:palm:contacts:toleranceMetres:)` with one to five
`(contact: DigitContact, weight: Float)` pairs. Pass the current animation
pose and a finite weight in 0...1 for each pair. Zero keeps the source
links, one applies the fit, and intermediate values blend their local
rotations. All targets must be feasible even at zero weight. Pad tolerance
applies to full contact. Both the fitted endpoint and the returned sample
must satisfy the joint limits. Check each sample and retain the last
accepted pose on rejection. An accepted sample cannot certify the entire arc.

The fixture closes from tick 370 to 382, turns the handle 20 degrees
through tick 403 and restores open fingers at tick 415. The replay checks
GPU-deformed pad and palm vertices against the rendered bar in its local
frame. The following limits are diagnostic regression criteria.

| Measurement | Limit |
| --- | --- |
| Little finger bend minus index bend at ticks 376 and 409 | At least 0.2 radians each, with all four distal angles in descending order |
| Extra index-to-little fingertip spread at tick 430 | At least 8 mm along the palm's local Z axis above bind knuckle spacing |
| Pad and palm error during the turn | 1 mm each over 22 samples (43 at half speed) |
| Hand vertex penetration into the bar, ticks 335–455 | 1 mm |
| Change in tip-to-pad distance | 0.1 mm |
| Proximal, distal and wrist rotation | 0.6, 1.65 and 0.6 radians respectively |
| Digit fit and blend CPU p99 during active curl | 0.25 ms |
| Pixels changing above three RGB code values when only fingers open at tick 394 | At least 500 close and 3 in the route camera |

The standard grip keeps its 24-joint, 1,536-byte palette and 2 MiB logical
skin limits. These checks
sample vertices and poses. They cannot rule out triangle intersections
between samples, certify anatomical limits or establish grasp forces or
physical display performance. The default rotating bar stays loaded.

### Five-digit grip

Add `--opposition` after `--study` to exercise a two-link right thumb
on the rotating handle or cup. The existing four-finger command retains
its rigid thumb. Both paths use the same contact solver and event timing.

```sh
demo=.build/release/aegis-demo
"$demo" --rig-clip-check --locomotion --course level --grip small --study --opposition
"$demo" --rig-clip-check --locomotion --course level --grip large --study --opposition --cup --slow --fixed
python3 -B Scripts/test-demo-arguments.py "$demo" --with-metal -k test_rig_thumb_opposition
```

This separate fixture uses exactly 26 joints and a 1,664-byte palette.
It retains the same mesh, logical skin, motion, timing and penetration
limits. The thumb base and distal rotations are limited to 0.6 and 1.0
radians from rest. Require the Metal-deformed thumb tip within 1 mm of
its anchor on the opposite face for every hold sample. At tick 394,
opening only the thumb must change at least 50 close-view pixels.
At tick 415 the tip must clear the handle plane by at least 15 mm.
This measures one point at release. It does not certify thumb volume,
finger-to-finger clearance or continuous collision.

### Cup pickup and interrupted reaches

On the level course, add `--cup` to the grip study in either the lab or replay.
Place flags after any valued options. The fixed cup view looks past the shell
so opening the fingers remains visible at route distance.

```sh
demo=.build/release/aegis-demo
"$demo" --rig-clip-check --locomotion --course level --grip small --study --cup
"$demo" --rig-clip-check --locomotion --course level --grip large --photo 394 0 0 1 --study --cup > cup.png
python3 -B Scripts/test-demo-arguments.py "$demo" --with-metal -k test_rig_cup
```

Only accepted animation events attach the cup at tick 382 and release it at
403. While attached the handle follows the posed wrist. Require 21 attached
ticks, a 90 ± 1 mm lift, at most 1 mm slip and 20 mm travel per sample,
then a return within 1 mm of the stand. Check one actor across both shell
changes (48 to 16 sides at 389 and back at 398). At 394 omitting the cup
must change at least 50 close-view pixels. The grip limits above still apply.

Fork the replay for cancellation before contact, a target moved 3 m out of
reach and removal during the lift. Each fork checks 48 whole ticks for stale
events and ownership and renders the final snapshot. Limit joint changes to
0.3 radians and 90 mm per tick. The arm must match the ongoing gait after
24 ticks. `Skeleton.blendedPose(from:to:subtreeRoot:weight:)` blends the
interrupted pose over live animation with weight fading from one to zero
only below and including the shoulder. These are kinematic fixture checks.
Removal simulates a missing target without exercising resource eviction.

For controller-driven gait, call
`SkeletalClipPlayer.advance(seconds:distanceMetres:metresPerCycle:)`
with nonnegative accepted distance and a positive cycle length. Phase is
distance divided by cycle length. Fade time advances in seconds even if
a step is blocked. An invalid update preserves the previous phase and pose.
Use a separate clip for reversing or stepping sideways.

### Short presentation check

    .build/release/aegis-demo --rig-lab --locomotion --course level --lighting overcast --curb --study --performance --phonemes --volume --secondary --reaction --window-smoke

Run with an unobstructed desktop. The short probe requests 60 Hz and advances
one scripted input per draw attempt. Within five seconds it requires three
distinct replay indices with changed joint transforms and three distinct
positive presentation times. Each drawable must pair with its own completed
command and a finite positive GPU interval. Both callbacks must report times
at or after registration. The probe prints up to three joined samples even
if it times out. A rejected update, repeated pose or exhausted
take has no presentation ID. Exhaustion retains the final skinned frame.
The interactive lab without the smoke flag still consumes live input.

The matching `--rig-clip-check` reports `taggedPoseSteps` for the same trace.
It exercises input, pose identity, encoding and readback offscreen. Only a
drawable callback supplies a presentation time. The short probe does not measure sustained cadence or prove that pixels changed.
The longer resource and timing capture remains restricted to its rigid route.

### Mapped surfaces during locomotion

    .build/release/aegis-demo --rig-clip-check --locomotion --course ramp

The locomotion stream opts into a local texture footprint for unshadowed
mapped skin draws, including diffuse probes. Each fragment measures UV
change across half a pixel in each axis on its own triangle. Colour,
metallic/roughness and tangent normals use those gradients with the
existing mip chains. Static draws, disabled deformation, directional
shadows and the analytic environment keep their existing sampling paths.

Under a diffuse probe, a visible sleeve could turn black when either the
smooth normal or the normal map pointed behind the camera. The mapped
skinned pass derives a camera-facing plane from the deformed triangle.
It uses that plane for a reversed shading normal and blends back to the
authored normal over the first quarter of the plane's view cosine. This
applies separately to the base and clearcoat. A degenerate plane keeps
the existing normals. No light is added. Static, unmapped and snapshot
draws keep their previous shading. The shared shader source and optional
library need matching digests. The [ABI 21 bindings](../adr/0132-snapshot-metal-library-artifact.md#abi-21-posed-shadow-receivers)
have not changed.

The replay compares all three deformation slots at rest. It requires the
same initial pose, camera, placements and exact image bytes on interrupted
and endpoint resets within the run. The Metal test uses a tilted checker
and independently averaged colour and surface maps. These are local
repeatability checks. Pixel identity across devices is outside the test.

### Original clothed surface study

    .build/release/aegis-demo --rig-lab --locomotion --course level --curb --study --volume
    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --study --portrait --slow

`--study` replaces the plain head and hands with an original diagnostic
model. It uses the existing skin pass, a shared opaque metallic–roughness
renderer and the same controller. The head profile places the crown at
1.75 m in the shorter bind pose and the eye centres 63 mm apart. The model
has four fingers and an opposed thumb on each rigid hand. Palm landmarks
remain the reach contract. The [optional grip study](#rotating-handle-and-finger-contact)
articulates the four right fingers on the level course.

The nose and eye sockets use a larger share of the 32 head columns.
The cheek and chin contours use the [Courtyard adult](courtyard-house.md#courtyard-heads-and-potted-plant)
as a shape reference. The rig keeps its own geometry, skinning and UVs.
The cheek tapers off below the eye and the jaw has a recess behind the
animated lips. Each nostril is a dark surface fitted below the nose tip.
The 320 × 144 pigment map follows the same angle and adds eye folds,
stubble and variation along the hairline. The eyelids sample the socket
in bind space. The lashes follow the lid anchors, with less travel at
the corners. At mesh construction the brow follows the triangulated
forehead. Each brow triangle is sampled at quarter intervals at rest,
at the take's 3 mm lift and where the path crosses the ridge. Missing
support, intersection or a depth gap over 2.5 mm at any sample rejects
the study. The same check uses a 1.2 mm limit on the rigid nostril
surfaces. These samples do not bound every point between keys.
The sclera darkens near the corners and upper lid. The face has
regional roughness. Hands and ears share the fine normal detail
with a separate roughness map. Directional texture detail breaks up
highlights on an opaque crown and nine overlapping locks. The jacket has
a mapped seam and fabric normals. The collar, cuffs and trousers share
a ribbed normal map. The sleeve tops and the surrounding jacket
band follow the chest. The mesh builder requires the top rings to sit
at least 1 mm inside the band at their height. This check covers the
two open sleeve ends. It cannot guarantee a sealed collar or eliminate
clipping through every pose.

The ordinary study has 2,637 vertices, 11,730 indices and 13 materials.
Check its single-mesh table against 1 MiB and the nearby observer
fixture against the existing 8 MiB limit. These are logical registration
estimates. The default walk export uses the original plain figure.

The iris, sclera, lid edge, mouth and enamel use separate surfaces. Clearcoat
approximates the wet interfaces. The shared opaque pass has no corneal
refraction, tissue subsurface transport or transparent strand rendering.
These original proportions and surface controls are diagnostic targets,
without human scan, clinical or photographic validation.

`--portrait` follows the head region with the controller heading. Use it
only with `--study` and omit `--fixed`. The original walk pack describes a
different mesh and remains incompatible with the study. The same replay
checks still cover deformation, camera continuity and planted contacts.

For a still, combine the portrait camera with the existing photo controls.
Zero orbit and unit scale use the replay view. Orbit rotates around the
head region. Inspect the open eyes, both blink peaks (84 and 346) and
the jaw at tick 334 from the front and sides. For example, use a new
output file for each view.

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --lighting overcast --photo 334 35 0 0.8 --study --portrait --performance --phonemes --diffusion > speech.png
    python3 -B Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal -k test_study_portrait

For matched portraits, keep the level course, `--curb`, `--study`,
`--portrait`, `--performance`, `--phonemes`, `--volume` and `--diffusion`.
Use pitch 0 and scale 0.85. Compare tick 370 at yaw 0, −35 and 45
degrees. Repeat yaw 0 under overcast, interior and rain lighting. The
CLI regression checks changes and repeatability. Judge the shapes and
surface response separately in the saved views.

The orbital contour, lid edges, brow taper and lip shapes belong to the
lab mesh. The blink check below samples three views. It cannot certify
arbitrary angles or continuous skin around the eyes.

### Direct-light diffusion on one convex patch

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --lighting overcast --curb --study --portrait --performance --phonemes --volume --diffusion

Omit `--diffusion` for the matched opaque control. This option designates
the study's face material. The renderer preintegrates a clamped cosine over
a spherical surface using 64 equal-probability radial intervals of a
Gaussian and an analytic average around each ring. The 129 RGB entries
occupy 2,064 bytes including alignment. The sun and point light use this
response for the diffuse term. Roughness, specular highlights, eye coatings
and incident probe light keep the existing model.

The study uses an 80 mm radius and illustrative red, green and blue lengths
of 3.6, 1.6 and 0.9 mm. These are fixture settings. The approximation assumes
uniform nearby reflectance, light direction and visibility. It cannot move
radiance across arbitrary geometry, resolve thickness or model a light
shining through an ear. There is no measured human tissue calibration.
The package-only profile requires a mapped surface and the local gradient
path. Shadow maps and the analytic environment are unsupported combinations.

### Independent expression and visual speech tracks

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --curb --study --portrait --performance --phonemes --volume
    .build/release/aegis-demo --rig-lab --locomotion --course stairs --long-legs --study --performance --slow

`FacialPerformance` validates two strictly increasing UInt32 tick tracks
within one caller limit of 1–4,096 keys. Use normalized gaze and brow in
−1…1 and blink, smile, jaw and rounding in 0…1. A missing track contributes
neutral values. Samples hold endpoints and interpolate with smoothstep.
The caller supplies nonnegative finite fractional ticks. Two binary searches
give random access, so a seek needs no decoder or playback history.
Reject bad input before replacing a known-good take.

`--performance` adds six head-relative controls to the study. The original
60 Hz take layers gaze, two blinks and a held smile onto the breathing and
movement clips. Add `--phonemes` for six silent mouth keys. The caller owns
phoneme alignment and any audio clock. The lab measures the lower-lip
control, with peak displacement of 8 mm at tick 334. It compares separate
body and expression digests across playback variants. At close range a
matched draw with the irises hidden must change at least 20 pixels with
eyes open and no pixels above three code values at either blink peak.
The portrait replay reports `visibleIrisPixels` for the tracked camera
and `turnedIrisPixels` at −35° and 45° using the photo orbit with pitch
0 and scale 0.85. Each view checks ticks 80, 84 and 346 in order. The
two additional views cost twelve serial offscreen draws over the entire
take. The interactive loop does no extra draws. Without a portrait
performance the turned list is empty.

These controls are a joint-driven articulation example. Audio synchronization,
anatomical jaw and tongue motion, arbitrary face rigs and blendshape import
remain unverified.

### Secondary panels on the original study

    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --study --performance --secondary --fixed --volume

On an extended course, `--study --performance --secondary` uses the remaining
two joint slots. Nine opaque hair cards and a folded pocket flap pin their
upper rows to the head and chest. A pair of damped offsets drives the other
rows. At 60 Hz a damped velocity reference follows signed turn rate, climb
and forward speed. Changes relative to that reference deflect the free
edges, with a bounded quadratic load from forward motion and turning.
The fringe responds faster than the flap. `fringeDrop` and `flapDrop`
report maximum downward offset in metres relative to the attached row's
rest pose. The nine cards use a shared guide with less travel at the sides.
From ticks 336 to 464 a reversible world-X gust acts through the carrier
heading. Its signed quadratic pressure presses the fringe against a
head-local displacement plane 1 mm behind rest, then lifts it away.
`DampedResponse3.resolveFrontContact(minimumZ:)` projects the free guide
and cancels inward normal velocity while preserving sliding. This is a
discrete local proxy, without strand collisions. `hairContacts` counts
contact ticks and `fringeRelease` measures subsequent outward travel.
The sampled GPU brow clearance remains a separate check.

The jacket uses the same pressure with a slower response and a chest-local
plane 1.5 mm behind rest. The top seam stays attached. Across the free hem,
the three authored folds vary the guide influence from 60% to 100%.
Require contact and subsequent release over 4 mm. After contact, measure
the range of chest-local Z displacement across the hem every 24 ticks
after subtracting each vertex’s original relief. Require over 2 mm
differential motion and at least 1 mm sampled chest clearance. This
models changing fold depth with skin weights. It does not solve layered
fabric, self-contact or continuous collision between samples.

The fixed
camera reduces target updates to every other tick beyond 3.45 m, returning
to full cadence at or below 3.35 m. The spring integration and body clocks continue
on every tick. Interpolated render samples use discarded copies.

Use one `AegisCore.SecondaryMotionCadence` per actor. Choose finite
distances with `0 <= fullMetres < reducedMetres` and a stride of 2–255
ticks. Call `advance(distanceMetres:cut:)` once per accepted tick. Refresh
on true and retain the previous target on false. Negative or nonfinite
distances return nil and leave the schedule unchanged. The initial tick,
either transition and a cut all refresh immediately. A cut also clears
the prior distance band. A reduced actor stays reduced until reaching
the full distance or closer. Keep authoritative motion and contacts at
full rate. The scheduler has constant storage and no catch-up loop.

    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --study --performance --phonemes --volume --weight-shift --double-support --secondary --fixed

Compare with tracking (omit `--fixed`) and with `--fixed --slow`, then
repeat with `--long-legs`. On this course `secondaryChanges` counts entry
into reduced cadence at the first tick and the return to full cadence.
Expect 145 reduced ticks and 504 target updates versus 576 updates while
tracking. Body, root and expression hashes, accepted-tick moving support,
held ticks, recovered contacts and logical skin bytes must agree across
views for each rig. The full pose includes hair and jacket motion, so
compare its hash only at matched camera settings across speeds.

The replay checks peak displacement, quiet release and per-step movement.
Every 24 ticks it compares actual GPU vertices with a conservative brow
height and the jacket front plane in parent space. These sampled envelopes
do not measure all intersections with the head, arms or other garments.
General cloth constraints, transparent strands and body pose LOD remain
separate. Omit the flag for the rigid study surfaces.

### Individual strands and two cloth layers on the moving figure

    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --long-legs --reaction --study --performance --phonemes --volume --secondary --surfaces --fixed
    .build/release/aegis-demo --rig-lab --locomotion --course stairs --lighting overcast --study --performance --secondary --surfaces --volume --portrait

Use a release build. Add `--slow` to the replay for half-speed sampling,
or omit `--fixed` to track the body. The extra `--surfaces` flag requires
`--secondary` here. The separate [tabletop check](secondary-surface.md#local-strand-and-layered-fold-study)
still runs without `--locomotion`.

Ten four-particle guides supplement nine underlying locks. Each guide
has one fixed root and three free points. A finer companion shares its
row transforms but follows a different taper, sweep and length. That
gives 20 ribbons in one draw. Each carries three tapered fiber profiles
filtered over the local UV footprint. The direct and diffuse-probe paths
blend that group over opaque depth, keeping depth writes off. Draw order
within the group follows authored order. The underlocks and lashes
stay opaque. The brows also stay opaque unless the tailored study
uses the filtered fiber pass. The underlocks use two spans across
each lock to keep the combined mesh within 12,288 indices. Two
11 × 4 grids replace the single flap with a lining and a stitched facing.
Both pin the top row. Each free particle drives a render joint attached
to the fitted head or chest. The original 24 joints retain clip, event,
body and contact ownership. The display palette has 120 rigid transforms
(7,680 bytes) in each existing skin slot, with a 2 MiB ring limit.

Solve in the carriers’ bind axes. The existing locomotion and wind
responses supply displacement targets. Per-particle spring loads vary
along the strands, across the pleats and between layers. Head and chest
motion is applied once by the display palette. One forehead sphere and
three horizontal jacket bands constrain the free points. The fitted
shoulder, elbow, wrist and palm form three moving capsules on each arm.
Express each arm in both carrier frames and restrict each copy to the
corresponding particle range. The total is 16 proxies. The two arm
representations must reconstruct the same joint and palm endpoints in
world space within 0.01 mm at readback. Distance floors separate adjacent
strands, alternate columns in a fold and corresponding layer particles.
Four substeps use eight iterations nearby and six at reduced detail.
Select [swept sampling](secondary-surface.md) for the pairs and capsules.
Measure the largest attempted end correction in `sweepCorrection`.
Across each cloth row the change in curvature from rest resists bending.
Material-space wrinkle slopes gather around the snap and fade toward
the stitching. They move with the deformed tangent frame.
A failed solve restores the attached rest surfaces. Rotation follows
strand direction or a local grid normal so the fabric shading moves
with the folds. No new mesh upload is required on each tick.

The `movingSurfaces` replay report checks accepted and interpolated
samples. Require edge error ≤0.7 mm, residual penetration ≤0.1 mm,
signed layer depth ≥1 mm at matching nodes, tip response spread >0.25 mm,
step ≤3 mm and endpoint residual ≤1 mm. Every 24 ticks, compare the GPU
positions against the carrier-transformed particle coordinates at the
first vertex of each guide row and every fabric vertex (≤0.1 mm, pins
≤0.01 mm). The existing all-vertex skin check still runs. `pairOverlap`
and `proxyOverlap` are peaks in metres before correction. The stairs test
requires pair, forehead and jacket corrections above 0.001 mm each.
`limbOverlap` includes only contacts from ordinary playback. A limb
can move through the whole route without touching the fringe or pocket.

At tick 432 force an impossible proxy on a copy, check attached fallback
and retry. Compare each moving patch to its attached rest pose and compare
the loaded panels with the same positions and frozen shading basis.
Require at least ten pixels changing by more than three RGB code values
in one or more channels per comparison. Set `AEGIS_WEATHER_EVIDENCE_DIR`
to a fresh empty directory for the five matched PNGs and a separate
`panels-pressed.png` control. For that control, two copies use the
existing two-bone fit to move the right palm toward the outer hem.
One stops clear, the other presses and withdraws. This study closes
the fingertip ends and checks each finger root against the palm skin
at construction, including the thumb exposed by the press. Require a peak palm
overlap above 0.05 mm, an inward displacement above 0.1 mm compared with
the clear take and no palm correction on withdrawal. Read back the pressed
mesh, project the hand vertices into the facing triangles in chest axes
and require at least eight samples with minimum depth clearance from
zero to 15 mm. This samples one pose and excludes unsampled intersections.
The control does not affect live playback or count as a normal reach.
At the regular GPU checkpoints every ribbon tip must move more than
0.25 mm relative to its attachment at least once, including companions.
Compare the full
pose hash only at the same cadence policy. Body, root, expression and
event outputs must match the original take across detail settings.

The 60 filtered profiles share ten simulated guides. The strip edges
and companions have no independent collision particles. These checks
cover selected point pairs and local proxies. Full garment and strand
coverage, physical display quality and production qualification remain open.

### Change jacket fabric while two actors walk

    .build/release/aegis-demo --rig-clip-check --surfaces --wardrobe

Run two native sessions on the level course with different leg lengths
and a 24-tick offset. The fixed camera shows one actor on each side. The
two Metal queues draw serially into the same color and depth attachments.
At tick 96 compare a second pose of the taller actor, require over 500
changed pixels on its side only, and restore the original view. Deny
staging of the lead jacket and require byte-identical playback. Retry,
then switch to the prepared field jacket while a submitted old frame
waits on a Metal event. Require identical old output, over 500 changed
pixels on the lead side only after replacement, and motion on both sides
through ticks 144 and 168. A fresh `AEGIS_WEATHER_EVIDENCE_DIR` receives
`work.png`, `field.png` and `walking.png`.

The replacement changes panels, weave finish and pocket dye on identical
topology and preserves both simulations. The shared ledger caps resident
skin buffers at 3 MiB, staging at 512 KiB and total charges at 4 MiB.
Require three live rings during the swap, two after retirement and zero
on drain. These charges exclude renderer tables and driver allocations.
This offscreen study leaves different garment cuts, interaction between
actors, crowd throughput and user-driven outfit selection open.

### Tailored groom and jacket

    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --long-legs --reaction --study --performance --phonemes --volume --secondary --surfaces --tailored --fixed
    .build/release/aegis-demo --rig-clip-check --surfaces --wardrobe --tailored

For the first command, use `--portrait` in place of `--fixed` for
a tracking close-up or add `--slow` for the slower take. The locomotion
options also work with `--rig-lab` for manual playback. Omitting
`--tailored` keeps the 120-joint study. The standalone tabletop
check does not accept this flag.

The [tailored variant](../adr/0295-tailored-rig-study.md) closes the
crown and adds eight paired temple guides. That makes 18 moving guides,
36 strips and 108 filtered profiles. Companions share their guide.
The upper crown blends a small amount of the front guides into the
head attachment. Keep the hairline and whorl pinned. Check for more
than 0.1 mm of crown travel against the frozen guides on the GPU.
To stay under the existing mesh ceilings this variant uses 14 sides
on the trousers and 12 on the boots. Its 207 transforms take 13,248
bytes per palette within the same 2 MiB skin ring limit.

A second SecondarySurface includes the extra locks, three moving waist
bands, a back band pinned at the center front and four moving bands
on each sleeve. Circumferential interpolation preserves the primary
and parent blend across the elbow. The neckline, shoulders, elbow
crease, cuff seam and waist attachment row follow the underlying pose.
Turn each cuff inward and attach its inner rim to the palm. Check both
sleeve junctions and the palm overlap at construction.
The cage responds to changes in arm bend, wind and carrier motion.
Its four bind-space capsules constrain free guide points against the
head, waist and arms. Require those points to start outside their hulls.
Keep the two-layer pocket and its swept limb contacts on the original
solver. Solver exhaustion must restore the affected transforms to the
attached rig, then recover on a valid tick.

Inspect `movingSurfaces.tailored` for solver and GPU travel in the
order locks, waist, upper back, left sleeve, right sleeve. Require
each to exceed 0.25 mm from the same pose without cage offsets.
Require the same minimum for each new guide tip. Check seam and
pin errors up to 0.01 mm, edge error up to 0.7 mm, penetration up
to 0.1 mm, per-sample steps up to 3 mm and end residual up to 1 mm.
At the gust, require at least ten changed pixels against each
frozen control. Set `AEGIS_WEATHER_EVIDENCE_DIR` to a fresh directory
to inspect `locks.png`, `jacket.png` and their `-rest` controls.
The jacket comparison omits scene boxes so the handle cannot obscure
the waist.

The wardrobe variant compares a short field jacket with the same
fabric plus a flared band of 17 vertices and 32 triangles. Ease over
the thighs adds depth without widening the side seams. The lower edge
shares motion between the simulated waist and each advancing thigh.
Weight on the thigh fades at the front and back center. All original
vertices, indices, materials and weights must match. Require more than
20 changed pixels from the cut alone. Check the two hem bands for
transverse triangle crossings with both upper trouser meshes at rest
and on 144 sampled lead poses, including the approach to the swap.
The additional `fabric.png` records the short control. All previous
denial, pending-frame, peer isolation and drain gates still apply.

The cost rows report p95 and p99 in milliseconds for 96 lead steps
alone, then with a second walker 24 ticks ahead. Simulation covers
the session step, including the pose and scene update. Palette upload
measures only the synchronous CPU copy into each shared Metal buffer.
For two actors sum the two copies per tick before computing percentiles.
Exclude GPU execution, driver allocations and the one-time mesh upload.

This offscreen diagnostic covers two compatible cuts of one original
jacket. It cannot establish arbitrary interchange, continuous
triangle contact, independent motion per visible fiber, production
art quality, display cadence or a consumer hardware tier.

### Relight the same study

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --lighting overcast --curb --study --performance --secondary --volume
    .build/release/aegis-demo --rig-lab --locomotion --course level --lighting rain --curb --study --portrait --volume

Use `--lighting overcast`, `--lighting interior` or `--lighting rain` before
the standalone study flags. Omit the legacy direct-SDR `--warm` flag.
Each preset supplies an original 16 × 8 diffuse environment, point light
and locked PBR Neutral exposure, respectively 0, −0.25 or −1.25 stops.
The scene uses linear RGBA16Float and resolves to SDR. Rain uses a cool
night setup and the storm endpoint's jacket wetness at 900 permille.
Precipitation, wetting transitions and HDR display output are outside this
comparison.

The serial check compares actor and empty-stage renders at ticks 0, 110
and 390. It counts pixels differing by more than three codes, including
those with all three channels at most 3 or all at least 252. This measure
does not detect individual-channel clipping. Both paths use the same
lighting parameters and tone map.

### Moving character lighting (#79)

    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --lighting overcast --long-legs --reaction --study --performance --phonemes --volume --secondary --surfaces --tailored --portrait --diffusion --human-light

Use `--rig-lab` for native playback. Change only the lighting name to
`interior` or `rain` to compare setups. For the same pose without the new finishes, remove only
`--human-light`. In rain the lighting changes too, as described below. For a full-body view omit `--portrait`. The serial
`--frames` option writes 640 × 360 BGRA to redirected stdout. The normal
take has 576 steps plus the initial frame. Use `--slow` for half speed.

This opt-in requires the study, diffusion and a lighting preset. The
mapped skin probe shaders in `Street.metal` use the existing skinned
vertices, mip gradients and frame ring. A package-only table selects
finishes by material handle. Standard draws and other registered meshes
retain their original shaders. Missing materials, incompatible diffusion
or fringe roles, and hair or cornea without a normal map and validated
tangents fail during renderer construction. The snapshot and vertex
history diagnostics are separate paths.

- The face uses matching 320 × 144 pigment, relief and finish maps.
  Finish red attenuates indirect light around folds and sockets. Green
  controls roughness. The direct diffuse term uses the study profile.
- The iris moves beneath a convex highlight using a bounded view-dependent
  UV offset. Lids still hide the patch geometrically. The offset and
  limbal ring approximate depth. No ray tracing or measured anatomy.
- Hair highlights follow the deformed strand direction. Cloth gains a
  grazing sheen. Moist surfaces retain their authored clear coat.
  A cosine-filtered sky/floor probe provides broad reflected contrast.
  It cannot resolve a room reflection or cast a local shadow.
- Normal derivatives broaden narrow specular lobes within a pixel.
  This pass uses no history, new draws or per-frame texture uploads.
  Two full RGBA8 face maps including mips total 491,464 logical bytes.
  The additional maps and fallback texels fit within 512 KiB per study
  relative to the control. This excludes allocation rounding, staging
  and CPU scratch. The skin ledger reports deformation buffers separately.

The tailored head shares six spans between each upper lid and its lash
strip. Both follow the same blink weights, with less travel at the corners.
The extra four quads bring the stair study to 2,846 vertices and 12,186
indices. Even with the longer jacket the count stays at 12,282 of 12,288
indices. The crown has a shallow part and the underlocks vary in length
and lean. With layered surfaces and human lighting, the 128 × 64 color
and normal maps mirror their half rows so the edges still agree after
mip reduction. The lower ring of the crown recedes into the temples.
Swept root pigment fills the transition in the human lighting preset.
Both tailored brows use the fringe material on their existing strips.
The fiber direction follows the arch and the ends taper toward the ears.

The tailored globe, tear line and lid share a shallow rise toward the
outer corner. It peaks 60% of the way from the eye center to the temple
corner, then returns to zero at the corner. Human lighting grades the
iris texture beyond the dark ring into the white of the eye and shades
the white near both lid margins. These are baked colors on the existing
patches. They do not simulate tear flow or changing lid shadows.

For rain, human lighting adds a broad warm source on the +Z side of
the 16 × 8 diffuse environment and a weaker bounce below the horizon.
The source stays fixed in the world. A rougher clear coat on the jacket
and pocket spreads the highlight. The original cool point light,
900 permille wetness and −1.25 stop exposure remain fixed. Compare the
combined rain setup against the original. This does not isolate material
changes and does not simulate falling rain or dynamic reflections.

For the command above, inspect `blinkSamples` at ticks 80–93 and 342–352.
Each row compares the rendered eyes against the same pose with the irises
hidden, counting differences greater than three RGB codes. The views are
front, left (−35°) and right (+45°). Require at least 20 pixels before
and after each blink, partial coverage during travel, and exactly zero
at 84–86 and 346. Compare the same integer ticks with `--slow`. The
check measures iris coverage. Inspect the eye whites and lash edges
separately in the close-ups. The reference is an original offscreen
diagnostic actor resolved to SDR.

### Moving face study

Append one of `--soft-face` and `--angular-face` to the human-light
stair command above. These original adult head studies require
`--tailored` and `--human-light`. The unflagged study is the control.
Use the same options with `--rig-lab` for interactive playback.
For a reproducible close-up use the offscreen route below.

```sh
.build/release/aegis-demo --rig-clip-check --locomotion --course stairs \
  --lighting overcast --photo 10 0 0 0.65 --long-legs --reaction --study \
  --performance --phonemes --volume --secondary --surfaces --portrait \
  --tailored --human-light --diffusion --soft-face > face.png
```

Remove `--photo 10 0 0 0.65` and the redirection for the replay JSON.
Change only the light to `interior` or `rain` for matched views. Compare
`--slow` at accepted ticks. Replace `--portrait` with `--fixed` for the
whole-body camera and reduced secondary cadence. This keeps the same
geometry and lets texture mip selection follow pixel coverage.

- The two jaw, chin, nose and cheek profiles share the same skeleton.
  Smile lift fades into the cheeks before the nose and lower lid. Pigment,
  small folds, relief and roughness share the skin chart. Each profile
  supplies separate RGB lengths to the existing direct diffuse model.
  The nose wings, philtrum and folds around the lips contribute relief
  independently of the pore roughness. The arch above each eye tilts
  away from the brow ridge. At bind time the fitted strips sample each
  triangle in twelfths through the supported 3 mm brow lift.
- The lowest fitted head ring returns under the chin into the neck.
  At bind time the collar, jaw and upper neck rims must lie at least
  1 mm inside their supporting bands. Every 24 accepted ticks the replay
  tests all 33 jaw rim vertices against both rigid end planes and all 32
  deformed neck triangles read back from Metal. `faceStudy.jawSamples`
  is 25 on the stair route. `minimumJawInset` reports the smallest
  inward distance in metres and must be at least 0.001. This checks
  sampled poses only. The neck and ear use separate areas of the existing
  skin map for indirect occlusion. This shading is fixed to the surface.
  Compare `--photo 11 45 0 0.65` with the frontal view to inspect the
  lit cheek, recessed ear and shaded throat.
- `PortraitActing.restingPupil(illumination:)` gives the equilibrium
  drive used by the acting sampler. The lab uses normalized sky luminance
  before exposure and bakes one pupil per fixed setup. The reported radius
  is a fraction of the iris chart. The wet cornea and tear line keep
  the existing probe and key light. This does not animate light adaptation.
- The lash roots curl from the lid. Six independent strips per eye carry
  filtered tips with their own tangent frames. The crown UV join sits
  behind the head. Mirrored mip edges, staggered roots and filtered
  underlocks soften the transition. The fitted nape curves back into
  the head and combed locks vary the highlight direction. The head
  still uses a solid cap.
- Each preset caches eased gaze and brow motion at 60 Hz. Scrubbing and
  half ticks interpolate that track without consuming a second random
  sample. The authored blink, speech and body clocks remain independent.
  The chest samples at ticks 382 and 478 measure existing idle breathing.
- When `--phonemes` is active, `faceStudy` checks all nine lip pairs on
  Metal at 324, 341 and 377 (maximum separation 0.01 mm) and centre
  openings at 334 and 351 (9.70 and 3.81 mm, tolerance 0.01 mm).
  The tooth divisions and gum margin share one upper enamel surface.
  They are painted detail, with no individual tooth or tongue rig.

Each variant uses 2,894 vertices, 12,258 indices, 60 submeshes, 15
materials and 207 joints. The longer wardrobe cut is a separate test.
These are bounded SDR diagnostics. Authored likeness, measured skin,
anatomical muscle dynamics, individual strand scattering, continuous
geometry LOD and physical presentation need separate evidence.

For the tailored silhouette regression, capture the second blink from
the right. Keep the camera distance fixed so the bridge can occlude the
far lash naturally.

```sh
.build/release/aegis-demo --rig-clip-check --locomotion --course stairs \
  --lighting overcast --photo 346 45 0 0.65 --long-legs --reaction \
  --study --performance --phonemes --volume --secondary --surfaces \
  --portrait --tailored --human-light --diffusion > closed-right.png
```

Check that no dark lash projects past the bridge or exposes white.
Repeat with photo arguments `10 0 0 0.65`, `11 45 0 0.65` and
`12 -35 0 0.65`, using separate outputs. Check the open eye whites and
the transition from finer locks to forehead. A smooth opaque band below
the locks or a bright gap at the part fails the check. Iris counts alone
can miss both a projecting lash and an eye sunk too deeply into its socket.

Run the independent eye-white check on macOS after the release build.

```sh
python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal \
  DemoArgumentsTest.test_tailored_eye_whites_at_open_and_closed_poses
```

This uses `sips` to read the 640 × 360 overcast stills. At tick 10 each
eye must expose at least 20 bright neutral pixels on the temple side and
80 on the nose side. At ticks 84 and 346 the visible closed eye regions
must have zero matching pixels, including dimmer ones under the lid.
These crops and color thresholds apply only to this actor, lens and light.

Photorealistic likeness, display qualification and performance in a
pinned consumer remain open.

### Vertex history reference

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --lighting overcast --curb --fixed --study --performance --secondary --volume --history

`--history` requires a fixed-camera extended study in the serial check.
It copies the GPU-deformed vertices at three pairs of ticks (72/96,
264/288 and 360/384) after completion. It retains one reference pose,
never a borrowed buffer pointer. Vectors are previous minus current in
top-left pixels after removing opposing quarter-pixel jitter. Compare
against an independent double-precision camera calculation. The extra
shifted skin and empty-stage draws check raster response. Do not include
these diagnostic comparisons in a gameplay frame-cost claim.

The reveal control compares static background pixels with matched renders
without the actor. It uses color differences above three codes to construct
an earlier coverage mask. It compares a half-history blend to the existing
current-only rejection policy on that mask. This is an oracle-assisted
comparison at 24-tick intervals. It does not produce a visibility buffer,
resolve hidden mesh surfaces, or enable temporal accumulation. The normal
skinned path keeps drawing the current pose only.

### Walking past the storefront

Use the original diagnostic figure, storefront and follow camera. This
offscreen check needs macOS 14.4 or newer with reactive MetalFX. It
reports `unsupported` when that comparison is unavailable. The existing
[fixed study](../adr/0267-snapshot-skin-motion.md) retains its direct
rendering fallback.

```sh
swift build -c release --jobs 2
work=$(mktemp -d)
mkdir "$work/linear" "$work/volume"
demo=.build/release/aegis-demo
AEGIS_WEATHER_EVIDENCE_DIR="$work/linear" "$demo" --rig-clip-check --locomotion --course level --study --storefront --snapshot-skin
AEGIS_WEATHER_EVIDENCE_DIR="$work/volume" "$demo" --rig-clip-check --locomotion --course level --study --storefront --snapshot-skin --volume
```

The lab walks the figure parallel to the opaque shop, using the level
clip at ticks 72 through 88 and the same frozen lighting on every pass.
The custom HDR targets use the storefront's daylight horizon. Check at
least 1,000 clear native pixels per frame against that linear color within
0.001 per channel and check (1260, 20) within 0.01 in each reconstruction.
The camera translates 18 cm with unchanged orientation. Each mode saves
native, baseline, masked and corrected PNGs at ticks 72, 80 and 88 in a
fresh directory. Omit the environment variable to measure without saving.
The images use the fixed study's filmic display transform.

Two separate renderers reconstruct 640 × 360 to 1280 × 720 with the
same eight jitter phases. The baseline runs ordinary temporal MetalFX.
The second scaler exposes both the depth-masked output and the result
after local correction. Both runs must have byte-identical input color,
depth and motion. The first frame
and cut must have zero vectors over 0.05 input pixels. After the walk,
replay 72 and 73 with a new cut epoch. Both frames must reproduce the
original temporal outputs and motion exactly.

A third renderer first draws the empty shop for a native depth control,
then draws unjittered native color and depth with the actor. Classify actor samples
by comparing the full and empty native depths. For each visible background
sample, project its position into the previous camera. Count it as revealed
only if the prior actor was closer by more than 0.0002 in projected depth
and removing the actor cleared that obstruction within the same tolerance.
This nearest-pixel test ignores clear sky and samples outside the prior view.
Each of 16 transitions needs over 5,000 actor samples, at least 20 revealed
samples and over 20 actor motion samples differing from camera-only
projection by more than 0.25 input pixels. Predict camera motion from
the actual input depth and exclude samples that disagree with the
nearest native actor depth by more than 0.0002.

Read the JSON verdicts separately. A successful run can report a rejected
candidate. The comparison uses mean absolute RGB error after mapping each
nonnegative linear channel x to x/(1+x), clamping negatives to zero.
Aggregate by pixel across the 16 transitions for the whole image, actor
and revealed background. Reject an increase over baseline above 0.002 in
any region. Correction must also match or improve the masked result on
revealed background. An inactive comparison is inconclusive.

The three renderer budgets are 32 MiB each. Scaler texture limits are
9 and 17 MiB. Color and depth targets use 13,824,000 logical bytes and
one staging buffer uses 18,432,000 bytes. The check retains only the
previous depth pair and bounded current readbacks, plus two sets of
digests. Serial GPU command times include unequal diagnostic copies.
They exclude CPU analysis and do not measure presentation or comparative
renderer speed. This exercise cannot establish production character
quality, general ghosting control or qualification on another device.

### Posed shadow comparison

Add `--skin-shadow` to the storefront walk. Use fresh directories.

```sh
work=$(mktemp -d)
mkdir "$work/linear" "$work/volume"
demo=.build/release/aegis-demo
AEGIS_WEATHER_EVIDENCE_DIR="$work/linear" "$demo" --rig-clip-check --locomotion --course level --study --storefront --snapshot-skin --skin-shadow
AEGIS_WEATHER_EVIDENCE_DIR="$work/volume" "$demo" --rig-clip-check --locomotion --course level --study --storefront --snapshot-skin --skin-shadow --volume
```

All three renderers use the [posed directional map](../adr/0269-snapshot-skin-shadow.md).
A fourth renderer with the same 32 MiB limit supplies the direct unshadowed
control. Compare each `walk-*-native.png` with its `walk-*-unshadowed.png`.
The test uses the linear HDR values before tone mapping. All 17 native
depth images must match the corresponding controls exactly, as must the
character colors at samples closer than the empty scene. Count other
pixels where any channel falls by more than 0.01. Reject brightening
over 0.001 in any channel.

Use the independent CPU skin calculation from the rig replay. Project each
triangle along the view sun onto the authored y=0 pavement and then through
the unjittered camera. Test pixel centers within the projected triangles,
excluding the visible character. Limit the sum of triangle bounding boxes
to four image areas per frame. Require at least 500 darkened pixels and
at least 0.90 intersection over union with the projected mask each frame.
Intersect camera rays with the pavement. At least ten darkened samples
must fall within 20 cm of the posed stance ankle in three dimensions.

The `shadow` report gives per-frame counts and overlap. Its `shadowError`
compares the three reconstructions at currently darkened pixels across
all 17 ticks. Read the separate `newlyLit` comparison below for surfaces
the shadow has moved away from. For matched
command times compare `nativeGPUms` with `shadow.unshadowedGPUms` after
dropping the latter's first entry. Both then cover ticks 73 through 88.
The captures use one flat receiver and a diagnostic figure. They leave
photorealism, unrestricted shadow coverage and display performance open.

#### Newly lit pavement

The same `--skin-shadow` run compares two ordinary MetalFX histories.
The additional unshadowed renderer uses a separate 32 MiB budget and a
9 MiB scaler texture limit. Sharing the direct control renderer would
break pose history. Require identical input motion and depth between
these two histories, identical jitter phases and exact cut replay.
Compare `walk-*-baseline.png` with `walk-*-unshadowed-baseline.png`.

At each previous native pixel, subtract the shadowed RGB from the
unshadowed RGB after mapping nonnegative x to x/(1+x). Retain the mean
channel loss when it reaches 0.02. Refuse more than 32,768 samples.
Project each retained point into the next camera and use the nearest
pixel. Require depth agreement within 0.0002, visible background and
exact equality between the two current native colors. Both native samples
must unproject inside the pavement bounds and within 2 mm of y=0. Count observations
per previous pixel. Two samples can round to the same destination.

`shadow.newlyLit.signal` sums the prior native losses on this subset.
`residual` sums the positive part of the mean mapped channel loss between
the two current ordinary temporal outputs there. Require 16 transitions
with at least ten observations each and at least 500 in total. Report
`inconclusive` for insufficient support. Otherwise reject a residual
above 20% of the signal. Zero and half-strength controls check the
decision. A rejection remains visible even if the separate masked and
corrected reconstruction verdicts pass. Jitter, spatial filtering near
edges and history reuse can all affect this ratio. It cannot attribute
an error to a specific internal MetalFX operation.

The masked and locally corrected paths each have their own newly lit
verdict. Pair them with the corresponding output of a separate unshadowed
candidate renderer (32 MiB budget, 17 MiB scaler texture limit). Require
identical packed motion, depth and color inputs to the ordinary unshadowed
history and check both outputs repeat after the cut. The CLI test compares
`walk-*-unshadowed-masked.png` and `walk-*-unshadowed-corrected.png` with
the separate shadow-disabled run at ticks 72, 80 and 88. Read
`maskedResidual`, `maskedRatio`, `maskedVerdict` and the corresponding
`corrected` fields on the same observations and 20% limit. A successful
capture can still report a rejected reconstruction.

For a control, reset one additional ordinary scaler (9 MiB texture
limit) before every draw, alternating the two direct renderers. Use
the same jitter and require identical depth and HDR input bytes to
each corresponding history. Verify the scaler reset, exactly zero
motion vectors and byte-identical output at startup and the
cut. Compare `walk-*-reset.png` with `walk-*-unshadowed-reset.png`.
The same observations, signal and threshold yield `resetResidual`,
`resetRatio` and `resetVerdict`. This tests whether the error can
occur without prior frames. Reset also clears motion and can change
the reconstruction filter. Do not subtract the control from the
ordinary result or use it to override a rejection.

### One nearby observer

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --lighting overcast --study --performance --volume --social

The flat level study has one priority passer and one observer. Omit
`--curb`, `--portrait` and `--history`. The open lane uses an unobstructed
sight assumption. The observer uses `NPCDecision` to retain a sighting for
12 ticks and `NPCLocalAvoidance` to detect a conflict with remaining still.
A conflict starts a 24 cm sidestep. The passer glances toward the observer.
The observer returns once the passer is clear and the sighting expires.

Two discs of radius 0.28 m must remain separate over each synchronized
linear interval. The still-observer control must violate the clearance.
The scene checks attention, time spent yielding, recovery, placement
movement and a matched render with the observer omitted.

At spawn, a camera distance of at most 3.85 m selects seven baked
sidestep poses with the detailed head and hair. The farther view uses
three poses and the plain head. The observer uses discrete static meshes
within the same eight-entry table. This choice does not change the
60 Hz simulation. It does not establish continuous mesh animation, live
distance switching, close hand contact, general pedestrian navigation or
crowd capacity.

### Fixed-tick markers and a contact response

    .build/release/aegis-demo --rig-clip-check --locomotion --course level --curb --reaction
    .build/release/aegis-demo --rig-lab --locomotion --course stairs --volume --reaction --slow

Use one `SkeletalEventCursor` on an accepted integer timeline. Supply up to
4,096 ordered (tick, ID) pairs in ticks 1 through duration. A boundary
marker belongs to the ending cycle. Simultaneous IDs must be strictly
increasing and fit the caller's delivery limit (1–4,096). Successful
advances emit every crossed pair once in absolute tick order. Over-budget
advances return nil without consumption. Split the interval to retry.
Forward seeks intentionally discard skipped effects. Backward seeks
preserve the high-water mark. Use reset for a fresh playback.

Create a cursor with `SkeletalEventCursor(markers:duration:looping:maximumDeliveries:)`;
each marker is `SkeletalEventCursor.Marker(tick:id:)`. The initializer returns
nil for an invalid track or delivery limit.

Retain the committed cursor outside rollback snapshots. Never publish effects
from speculative copies. External delivery, acknowledgement and persistence
remain caller responsibilities. The lab commits its internal list with
the accepted motion, discards interpolated previews and has no external
side effects. A capped stall, pause during recovery and fresh reset must
preserve the expected 13 markers, including one shoulder contact.

For durable local state, `checkpoint(contentID:lifetimeID:maximumMarkers:)`
encodes the accepted high-water mark in a bounded 96-byte record.
`restoreCheckpoint(_:contentID:lifetimeID:committedThrough:maximumMarkers:)`
checks the supplied content and playback-lifetime IDs,
the exact ordered track and delivery limit, and the tick committed alongside
the effects. Restore into a fresh cursor, or a cursor no further ahead; a
failed restore leaves it unchanged. The game must choose unique lifetime IDs
and atomically persist its effect state with the cursor. A checksum detects
accidental corruption; it does not authenticate a record. Recovery to an older
generation rolls back both pieces of local state and can repeat effects already
sent externally. External delivery still needs its own idempotency protocol.
The rig reaction fixture can save its accepted effects and cursor together in
a disposable directory and restore them in a separate process:

    .build/release/aegis-demo --rig-reaction-checkpoint --record NEW_DIR
    .build/release/aegis-demo --rig-reaction-checkpoint --restore NEW_DIR

`--interrupt NEW_DIR` exits with status 73 immediately before publishing the
second generation. Restore replays this fixed, bounded lab route up to the
saved tick, validates the effect list and cursor, then checks the remaining
motion and contact against an uninterrupted take. A corrupt newest generation
falls back to the prior valid one; an intact but inconsistent record fails
closed. Use the same engine build for record and restore; this fixture does
not establish compatibility across revisions. These commands use a diagnostic fixture, not an independent game or
a general motion save. They do not prove physical presentation or external
exactly-once delivery.

`--reaction` on an extended course pre-rolls 60 fixed steps in a disposable
two-body Jolt world. A padded slider meets a stationary shoulder proxy.
A single observed contact supplies its tick and closing speed to a bounded
upper-body response. Any discarded batch, absent or extra onset fails the
take. Compare the chest with the underlying clip for recovery within 30
ticks, retaining the planted-foot and camera limits. This is a recorded
contact against a proxy. Live skinned collisions, ragdoll recovery and
durable event delivery remain separate.

### Transfer to the longer-legged figure

    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --volume --long-legs

`SkeletalClip.retargeted(to:maximumJoints:maximumKeyframes:)` creates a
bounded new take offline or at load. Use rigid source and destination
skeletons with matching joint IDs, order, parent links and directions of
nonzero local bind offsets. A changed bind pose needs a new skeleton ID.
The transfer applies each key's rotation relative to its old bind frame
in the destination bind frame. Local translation deltas stay in metres.
An incompatible take returns nil. Keep the prior binding and clip together
until a new set is admitted.

`--long-legs` transfers the original takes and fits the corresponding
second bind mesh. The two leg segments each change from 450 to 472.5 mm.
The lab refits feet and hands after transfer. Compare accepted root digests
with the original course and check each segment within 0.1 mm. The
transfer timer covers only clip conversion, excluding file reads, mesh
construction, stage setup and rendering. This pair does not establish
support for unrelated skeleton naming, arbitrary rest axes or general
humanoid mapping.

### Reproduce the diagnostic walk pack

The original mannequin, jacket maps, bind weights and sampled walk are
authored in `RigFigure.swift` and `RigMotion.swift`. They require no
download or external input. From the engine checkout, use a new temporary
directory and the release executable.

    demo=.build/release/aegis-demo
    work=$(mktemp -d)
    "$demo" --rig-clip-check --locomotion --export-walk > "$work/first.rig.json"
    "$demo" --rig-clip-check --locomotion --export-walk > "$work/second.rig.json"
    cmp "$work/first.rig.json" "$work/second.rig.json"
    "$demo" --rig-pack-check "$work/first.rig.json"
    "$demo" --rig-clip-check --locomotion --walk-pack "$work/first.rig.json" --curb

Use `--rig-lab` in the last command to inspect the same import in a window.
The pack carries one walk. The lab still supplies the other clips and the
controller. Its scripted landmarks require this exact bind layout,
influences, mesh and walk take. The walk uses 195 keys over 64 simulation ticks.
The lab allows only a 0.000002 quaternion component-vector distance for
renormalization. It rejects altered translations, scale or timing.
Use the generic reader for other rigs.

`SkinnedMeshPack.encode(binding:clip:limits:)` emits sorted-key V1 JSON
with a binary mesh from trusted, validated values. It rejects a mismatched
bind layout and caps output at the smaller of the given and lab limits.
Byte equality applies to repeat exports of the same in-memory source on
the same toolchain. Decoding may renormalize quaternions and weights.
The original source and rig format remain independent of Blender.

To exercise the V2 path with the same diagnostic walk, use the same
temporary directory and release executable as above.

    "$demo" --rig-clip-check --locomotion --export-walk --body > "$work/body.rig.json"
    "$demo" --rig-pack-check "$work/body.rig.json"
    "$demo" --rig-clip-check --locomotion --walk-pack "$work/body.rig.json" --curb
    python3 -B Scripts/test-demo-arguments.py "$demo" --with-metal -k test_walk_pack

Inspection reports `bodyKilograms` and the replay reports
`packedBodyKilograms` when the imported profile is active. This fixed
controller requires the selected authored profile, its four sole and palm
markers and the original mass on each contributing joint. It allows a
segment centre adjustment of 10 mm from the authored centre, plus 1 µm
for floating-point rounding. It refuses extra joint limits before playback
because the walk keys alone cannot establish that later controller poses
comply. A structurally valid pack can pass inspection and still fail this
controller's admission check.

Cook the second diagnostic proportion with its own mesh, rest layout,
segment centres and transferred walk. Select the same target at playback.

    "$demo" --rig-clip-check --locomotion --export-walk --body --long-legs > "$work/long.rig.json"
    "$demo" --rig-clip-check --locomotion --walk-pack "$work/long.rig.json" --course stairs --volume --long-legs
    python3 -B Scripts/test-demo-arguments.py "$demo" --with-metal -k test_rig_retarget

The V1 route still transfers the source walk at playback. V2 uses the
packed destination walk and skin directly after matching the reference
transfer and binding. Only the remaining takes need runtime transfer.
The setup timer includes validation of the imported take. Neither V2
profile can stand in for the other. Both use authored 70 kg diagnostic
weights. No measured adult reference or automatic body scaling is implied.
The generic reader supports coupled limits. Blender and OpenUSD tooling
retain their existing export formats.

## Blender export

Use an installed Blender to export one mesh and its armature from a trusted
local `.blend` file. The command runs in the background with automatic
Python execution disabled. Blender opens the source project before AEGIS
applies output budgets, so this is an offline authoring step.

    blender --background --factory-startup --disable-autoexec SOURCE.blend \
      --python-exit-code 1 --python Scripts/export-blender-rig.py -- \
      --mesh Panel --armature Rig --skeleton-id 77 --first-frame 1 --last-frame 3 \
      --output actor.rig.json

    swift run -c release aegis-demo --rig-pack-check actor.rig.json

The exporter samples every whole frame in the inclusive range at the
scene's frame rate. It converts Z-up bind geometry and rig transforms to
AEGIS Y-up and writes parent-before-child local tracks. It expects
triangulated geometry, an aligned mesh and armature, one linear armature
modifier, an opaque material, and at most four deform groups per vertex.
Live morph tracks, segmented B-Bones, envelope weights, preserve-volume skinning,
and mirrored or sheared local transforms are outside this subset. The
mesh uses vertex normals and material display color, roughness, and
metalness. The material node graph, texture maps, and custom split normals
are outside this export. The engine's authoring-pack limits still apply.
The output path must be new.

The fixture test creates its own source project and leaves Blender outside
the normal engine build and CI dependency chain.

    python3 Scripts/test-blender-rig-export.py /path/to/blender /path/to/aegis-demo

Use `--output-dir NEW_DIRECTORY` to preserve the synthetic source and
exports. Run the native Metal test against the retained file with
`AEGIS_TEST_IMPORTED_RIG_PACK=/absolute/path/to/first.json`.

    swift test --filter NativeStreetSceneTests.testNativeSkinReducerAndDirectSDRAndHDRPasses

The validated workflow uses Blender 5.3, an original two-bone panel and
two diagnostic sleeve layers at two resolutions.
It does not establish general Blender shader compatibility, direct glTF
rig import, or production character quality.

### Bake a named shape preset

Use `--shape-preset ID` to bake one stored Blender shape key into the
bind mesh. A game or artist chooses the IDs. Each ID is 1–63 ASCII
letters, digits, underscores or hyphens. Use the same ID on the garment
and its body patch when checking fit. This example uses the retained
fixture project.

    blender --background --factory-startup --disable-autoexec presets.blend \
      --python-exit-code 1 --python Scripts/export-blender-rig.py -- \
      --mesh SplitInner16 --armature Rig --skeleton-id 77 --first-frame 1 --last-frame 4 \
      --shape-preset broad --fit-body SplitArm16 --min-clearance-mm 1 \
      --max-gap-mm 15 --max-seam-mm 0.5 --output broad-inner.rig.json

Supply 1–64 presets plus the basis. The selected relative key must use
the basis directly, allow a value of one, be unmuted and have no vertex
group mask. The exporter takes the key's stored coordinates and vertex
normals at full strength. Preview slider mixtures are ignored. Its face
normals must point into the same hemisphere as the basis normals.
Missing keys, collapsed triangles and incompatible fits stop publication.
Files with shape keys still require explicit preset selection.

The baked V1 pack keeps the rig, clip and influences. The preset does
not move joints, update mass properties, animate a morph or establish
anatomical suitability. Select only shapes compatible with the bind pose.
The split sleeve fixture tests three radial profiles, two garment layers
and two resolutions. Replay a retained profile with
`AEGIS_TEST_SPLIT_SLEEVE_DIR=/absolute/path/to/retained-directory/broad`
and the split sleeve test below.

### Paired garment surfaces

For a garment built from an outward-wound body patch, set minimum normal
clearance and maximum paired distance in millimetres before export. This
example uses the retained test project's higher-detail inner sleeve.

    blender --background --factory-startup --disable-autoexec sleeves.blend \
      --python-exit-code 1 --python Scripts/export-blender-rig.py -- \
      --mesh Inner16 --fit-body Arm16 --armature Rig --skeleton-id 77 \
      --first-frame 1 --last-frame 4 --min-clearance-mm 1 --max-gap-mm 15 \
      --output checked.rig.json

Use one armature-space unit per metre. Both objects must satisfy the
linear export subset, share the same armature and have identical ordered
triangle indices with corresponding vertices. Every vertex must be used.
The exporter checks relative transforms and bindings at each frame and
applies the normalized export weights to the rest vertices using the
sampled joint matrices. The body patch is only a reference. The output
remains a V1 garment pack. Failures precede publication.

At bind and each whole frame the check rejects collapsed or oppositely
oriented triangles. At each paired corner it projects the displacement
onto the body face normal and also measures its full length. The smallest
projection and largest length bound corresponding barycentric points on
each triangle pair. The log gives both extrema and the sample count.
The additional work limit is 262,144 for (vertices + triangles +
two endpoint comparisons per seam edge pair) times
(frames + 1). No per-frame surface history is retained.

Run the retained exports through the native offscreen SDR and HDR-to-SDR
passes with the following command. Three in-flight skin slots require
11,584 logical bytes for 40 vertices or 22,784 for 80 vertices. The test
checks rejection one byte below each budget, motion and reset.

    AEGIS_TEST_SLEEVE_DIR=/absolute/path/to/retained-directory \
      swift test --filter NativeStreetSceneTests.testPairedSleevesThroughNativeSkinPasses

#### Stitched boundaries on split meshes

For panels in one garment mesh, create an integer edge attribute named
`aegis_seam`. Assign the same positive ID to the two boundary edges of
each stitch. Give the next pair a new ID. Leave intentional openings at
zero. Require a check with `--max-seam-mm` and the body fit arguments.

    blender --background --factory-startup --disable-autoexec sleeves.blend \
      --python-exit-code 1 --python Scripts/export-blender-rig.py -- \
      --mesh SplitOuter16 --fit-body SplitArm16 --armature Rig --skeleton-id 77 \
      --first-frame 1 --last-frame 4 --min-clearance-mm 1 --max-gap-mm 15 \
      --max-seam-mm 0.5 --output stitched.rig.json

Each edge must have one incident triangle. The pair must use four distinct
vertices. Opposite face winding determines endpoint correspondence, and
adjacent stitches must agree on each vertex's partner. At bind and each
sample the exporter measures both endpoint distances. Their maximum
bounds the separation along the paired straight edges. A missing or
empty attribute, malformed pairing or excessive gap stops publication.
The attribute is authoring metadata and does not change pack bytes.
Omitting the option skips seam validation.

The retained fixtures have four edge pairs and a 0.30 mm opening. Run
the split exports with their own three-slot skin budgets of 12,984 and
24,184 bytes for 45 and 85 vertices respectively.

    AEGIS_TEST_SPLIT_SLEEVE_DIR=/absolute/path/to/retained-directory \
      swift test --filter NativeStreetSceneTests.testSplitSleevesThroughNativeSkinPasses

These checks cover the sampled linear skin model. They cannot establish
closure of untagged seams, coverage outside the paired patch, clearance
from unrelated triangles, collision between garments, or fit between samples. Verify
author-provided winding, scale and correspondence separately. The sleeve
test is a procedural bend fixture without measured human anatomy.

## OpenUSD offline compilation

A trusted local single-layer USD, USDA, or USDC stage can be converted offline
with Python and the `pxr` OpenUSD bindings. For example, Blender 5.3 includes
its own Python with those bindings. The compiler opens the stage before it can
check all content budgets, so it is intended for trusted local authoring input.
It writes a new file and reports the source SHA-256 in its JSON result.

    /path/to/python3 Scripts/compile-usd-skel.py source.usdc \
      --mesh /Root/Panel --skeleton /Root/Rig --animation /Root/Walk \
      --skeleton-id 77 --start 1 --end 3 --output actor.rig.json

    swift run -c release aegis-demo --rig-pack-check actor.rig.json

Name one Mesh, Skeleton and SkelAnimation by absolute prim path. The mesh must
bind the named skeleton, have static aligned transforms, identity geometry bind,
classic linear skinning, a triangulated right-handed mesh with vertex normals,
and one opaque display color. Optional non-indexed `primvars:st` vertex UVs are
preserved in original vertex order. External assets and layers, blend shapes,
subdivision, indexed skin or UV primvars, face-varying data, and material graphs
are outside this subset. A mesh may have up to 4,096 vertices and 4,096
triangles and at most four skin influences per vertex. Influences are remapped
from the mesh's joint order and normalized. More than four lanes are rejected.

The skeleton's authored joint paths must be unique and parent-before-child.
Its global rest transforms must match its bind transforms. The named animation
may use a different joint order or omit joints, which retain their rest locals.
The compiler samples every integer USD time code in the inclusive range and
converts `timeCodesPerSecond` to seconds. It converts Y-up or Z-up stage units
to right-handed Y-up metres. Joint transforms must decompose into finite,
positive-scale TRS without shear. Joint IDs are the original skeleton order,
starting at zero. An ID identifies the whole compatible layout and bind pose,
so the consumer assigns it and must not reuse it for a different skeleton.
A stage is limited to 64 MiB, 256 joints and 4,096 total sampled joint keys.
The generated pack must also satisfy the existing lab byte and structure caps.
The input is selected explicitly and the compiler does not add USD to the game
runtime. It does not compile USD materials, textures, blend shapes, or scenes.

Run the synthetic conversion and refusal fixtures using the same Python:

    /path/to/python3 Scripts/test-usd-skel-compiler.py /path/to/aegis-demo

Use `--output-dir NEW_DIRECTORY` to retain the generated original fixture and
pack. Set `AEGIS_TEST_IMPORTED_RIG_PACK` to that pack when running the native
Metal test described above. These tests cover a small two-joint panel; they do
not establish broad USD compatibility or production character quality.

### Replaying the transfer and marker checks

Engine revision `30f7c1ef07f25ef8b088525fdedf069ad9d640e5`, Apple M1 Max,
macOS 27.0.1 (26A434), Swift 6.4. These checks use the original diagnostic
rig and an offscreen Metal target. Both algorithms run on caller-owned
data. No external game or presentation result is inferred.

Run the following after a release build. Repeat the last ordinary stairs
transfer nine more times to measure ten conversions of the six takes.
The ramp and stairs supply their own support geometry.

```sh
swift test --filter 'SkeletalTransitionTests|SkeletalEventCursorTests'
for course in level ramp stairs; do
    set -- .build/release/aegis-demo --rig-clip-check --locomotion --course "$course" --reaction --volume
    if [ "$course" = level ]; then set -- "$@" --curb; fi
    "$@"
    "$@" --long-legs
done
"$@" --long-legs --slow
```

The original budgets and worst observed values across these 16 processes
were as follows. For ten conversions the maximum bounds nearest-rank p95.

| Check | Limit | Observed upper bound |
| --- | ---: | ---: |
| Clip conversion | 10 ms | 0.059 ms |
| CPU pose p95 / p99 | 3 / 8 ms | 0.026 / 0.056 ms |
| GPU command p95 | 33.34 ms | 0.842 ms |
| Logical deformation storage | 2 MiB | 388,632 bytes |
| Segment error | 0.1 mm | 0.00027 mm |
| Stance drift / palm error | 2 / 3 mm | 0.00057 / 0.00033 mm |
| Joint step / rotation | 90 mm / 0.30 rad | 52.28 mm / 0.162 rad |

The two proportions produced identical accepted root digests per course.
All reports had the same 13 ordered event IDs and ticks. The reaction
started at tick 461. Ordinary runs sampled 577 frames and half speed
sampled 1,153. The native take is one-shot. The cursor regression replays
the recorded sequence twice with rollback, a rejected oversized interval
and a forward seek. The procedural pose itself is not restored from a
network snapshot.

See [transfer rejection and recovery](../../Tests/Unit/SkeletalTransitionTests.swift),
[the cursor](../../Sources/Core/SkeletalEventCursor.swift),
[its delivery tests](../../Tests/Unit/SkeletalEventCursorTests.swift)
and [the sample consumer](../../Samples/NativeWindow/RigReaction.swift).

### Single frame photography

From a release build, redirect to a new disposable file.

```sh
.build/release/aegis-demo --rig-clip-check --locomotion --course level --photo 370 20 5 1 --curb --study > frame.png
```

The parameters are an integer tick within the take, horizontal orbit
in degrees (−45 through 45), elevation change (−10 through 20 degrees)
and distance multiplier (0.65 through 1.5). Place the option after course
and lighting and before boolean flags. Use ordinary speed and a moving
camera. No history replay, raw frame stream, window or desktop capture.
The diagnostic session steps to the requested pose and pauses. The still
uses a separate camera, then the session resumes and is discarded. The
caller owns stdout and must discard failed output.

Acceptance on the level take requires one 640 × 360 SDR sRGB PNG,
exact RGB parity with the normal BGRA replay at zero offset, a changed
view after orbit, identical repeated pixels and recovery from invalid
coordinates. Allow 8 MiB for the existing frame plan, 2 MiB for encoded
output, 5 s and 256 MiB process peak RSS per still. No video recording,
live display, UI or production camera qualification is implied.

On the Apple M1 Max with macOS 27.0.1, Swift 6.4, the release binary
SHA-256 was `840df360d53fb8f40226018eb1470dd149a0e9082d9558368942923f690925df`.
With pitch zero, scale one and yaw 0 or 20, the level example took 0.06 s
each with peak RSS of 28,213,248 and 28,278,784 bytes respectively.
Run `python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal`
for invalid inputs, repeatability and image dimensions. For the pixel
control, run the same take without the four photo parameters and flag,
adding `--frames`. Compare the 921,600 bytes at zero-based frame 370
with `ffmpeg -i frame.png -pix_fmt bgra -f rawvideo -` from the zero-yaw
capture. The two blocks matched exactly with SHA-256
`1e4928ae60a233715013aa1b901b28c575e65587977fa1ead20f364fdec1d469`.
The rotated view changes the framing and partly obscures the hand.

### Recovery and timing checks

The native `--rig-clip-check --locomotion --course stairs --volume --reaction`
take saves three value checkpoints. Ticks 93–95 straddle a measured wrap
of the walk phase. Ticks 370–371 cover reach and 466–467 cover recoil.
At each tick, step a checkpoint forward and compare local transforms,
delivered markers and the complete 640 × 360 color buffer with continuous
playback. At the last two ticks reject a seek past the end, reconstruct a
preview from tick zero and draw it with its own camera. One preview request
is bounded by 576 steps. It never publishes effects. A separate committed
cursor ignores a backward correction and skips interactions on a forward
seek before the shoulder contact. Only the gait loops. World travel does
not wrap. No live network rollback or external event delivery is assumed.

Run the normal and slowed controls after a release build.

```sh
python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal \
  DemoArgumentsTest.test_rig_retarget_preserves_root_and_contacts \
  DemoArgumentsTest.test_rig_contact_reaction_is_once_per_playback \
  DemoArgumentsTest.test_rig_visual_speech_preserves_expression_and_body
```

The retarget test exports an original walk, rejects a truncated copy,
then reloads the complete pack and compares transferred poses, root,
contacts and reach against in-memory playback. `setupMS` times construction
of the playback including optional file read and fitting. It excludes
renderer creation and replay. `transferMS` times only clip conversion.

`FacialPerformance.sample(audioFrame:sampleRate:ticksPerSecond:articulation:)`
takes a caller's absolute played PCM frame within a take of up to 24 hours,
8–192 kHz and 1–240 animation ticks per second. Invalid rates, times or
weights return nil. The caller owns buffering and clock corrections.
An articulation weight of zero removes jaw opening and rounding, preserving
expression, gaze and blink. The rig lab uses 800 frames per tick on its
synthetic 48 kHz timeline and interpolates between accepted ticks. This is
silent timing evidence. It establishes neither audio-device synchronization
nor a rendered distance policy.

#### Local replay measurements

On Apple M1 Max, macOS 27.0.1, Swift 6.4, the combined source at
`e40c58451f49118cf565f7bfeae446de55670a3d` passed the release commands
above. Normal, slow fixed-camera and portrait takes each delivered 13
ordered markers and matched all seven recovery images exactly. The
synthetic jaw peak occurred at tick 334. Over ten separate walk exports
and stair-course reloads with `--long-legs --volume`, pack, pose and root
hashes repeated. Maximum export wall time was 19.912 ms including launch,
setup 9.603 ms and transfer 0.0441 ms. Each was below its respective
2 s, 2 s and 10 ms limit. Maximum process RSS was 29,163,520 bytes
(limit 256 MiB). Maximum stance drift and hand error were below 0.001 mm
(limits 2 and 3 mm). Worst run p95 was 0.0105 ms CPU and 0.255 ms GPU
(limits 3 and 33.34 ms). These are offscreen lab measurements.

See [playback checks](playback-and-weather.md) for the separate diagnostic facial shape controls.

See [diagnostic vowel playback](vowel-rig.md) for the offscreen facial timing, articulation and interruption tests.

## Diagnostic body measurements

Create a [version 1 binding](../adr/0227-skeletal-body-binding.md) from the
exact skeleton, positive masses in kilograms and centres in joint-local
metres. Include one to 256 unique landmark IDs with local points and unit
axes. Use at most one contributing segment per joint and at most 256 joints
for this optional profile. The declared total and segment sum must agree
within one part per million. Unit axes must have squared length within
0.00001 of one. Reject a failed replacement before publishing it.

`sample(_:)` returns the pose globals, centre of mass, and landmark points
and axes in skeleton space. Positions include translation. Axes do not.
Compare two samples in the same coordinate frame with
`candidate.landmarkErrors(from: reference)`. Both must use the same landmark
IDs and meanings. Missing or extra IDs return nil. Results in ascending ID
order measure point distance in metres and directed axis angle in radians.
Twist around an axis requires another reference. Use `sampleWithSegments(_:)`
for the individual masses and posed centres in skeleton space, sorted by
joint ID. Opposing errors can cancel in the aggregate centre of mass.
The diagnostic walk export
checks 17 uniformly spaced poses including both endpoints against the authored
take before writing a V2 pack. Joint IDs and masses must match exactly.
Landmark points and segment centres must agree within 0.00001 metres and
axis directions within 0.00001 radians. This checks round-trip fidelity, not anatomical accuracy.

Keep the profile and skeleton together. The application must give a new ID
to a changed ordered rig and verify any measurement catalog and rights.

Before installing a candidate, call
`candidate.mismatch(from: approved, centerToleranceMetres: tolerance)`
against a trusted profile for that particular rig. Keep the working body
on any mismatch. The check requires the same skeleton ID and ordered rest
layout, source including reference ID, contributing joints, masses, joint
limits including coupling, and landmark IDs, attachments, points and axes.
Segment, limit and marker row order is immaterial. Only the Euclidean
distance between corresponding joint-local centres has a tolerance, zero
by default. Supply a finite nonnegative value in metres. The comparison
uses the existing 256-row bounds and belongs at load time. A matching
catalog ID cannot prove the source, rights or measurement accuracy.

### Coupled joint limits

Pass `jointLimits:` to the version 1 initializer to restrict selected
joints. Omitting the argument keeps the original behavior. Define at most
one limit per stable joint ID. The joint centre is its rest translation in
the parent frame. A limited joint may move that offset by at most 0.000001 m
for interpolation rounding. Leave translating roots unrestricted.

Run this example in a Swift executable linked to `AegisCore`. It isolates
the [five-digit fixture](#five-digit-grip) coupling on two synthetic
hinges. Its lengths, mass and angular limits are illustrative.

```swift
import AegisCore
import simd

func measure(_ childAngle: Float) -> SkeletalBody.Sample? {
    typealias Limit = SkeletalBody.JointLimit
    let offset = SIMD3<Float>(0, 0.04, 0)
    let axis = SIMD3<Float>(0, 0, 1)
    guard let root = Skeleton.Transform(), let link = Skeleton.Transform(translation: offset),
          let rig = Skeleton(id: 1, joints: [
              .init(id: 24, parentIndex: nil, restLocal: root),
              .init(id: 25, parentIndex: 0, restLocal: link)
          ], maximumJoints: 2),
          let pair = Limit.Coupling(parentRatio: 0.72, toleranceRadians: 0.02),
          let base = Limit(jointID: 24, localAxis: axis, twistRadians: [-0.01,0.6],
                           maximumSwingRadians: 0.01),
          let tip = Limit(jointID: 25, localAxis: axis, twistRadians: [-0.01,1],
                          maximumSwingRadians: 0.01, coupling: pair),
          let body = SkeletalBody(version: 1, skeletonID: rig.id, skeleton: rig, source: .authored,
              kilograms: 0.1, segments: [
                  .init(jointID: 24, kilograms: 0.06, localCenter: offset/2),
                  .init(jointID: 25, kilograms: 0.04, localCenter: offset/2)
              ], landmarks: [.init(id: 1, jointID: 25, localPoint: offset, localAxis: axis)],
              jointLimits: [base,tip]),
          let a = Skeleton.Transform(rotationXYZW: simd_quatf(angle: 0.5, axis: axis).vector),
          let b = Skeleton.Transform(translation: offset,
                                     rotationXYZW: simd_quatf(angle: childAngle, axis: axis).vector),
          let pose = rig.pose(localTransforms: [a,b]) else { return nil }
    return body.sample(pose)
}

precondition(measure(0.36)?.landmarks[1] != nil)
precondition(measure(0.39) == nil)
```

In a running game, retain the rig and binding across samples. Only the
local transforms need to change.

Twist is the signed angle about the unit axis in local rest coordinates.
Swing is the remaining angular magnitude. Both use radians. The twist range
must include zero. A coupling requires a limited immediate parent. It bounds
the absolute difference between child twist and parent twist times the ratio.
Negative ratios allow opposite directions. Inputs may arrive in any order.
Binding follows skeleton order, with at most 256 limits and 2 KiB of twist
scratch per sample. Relative half turns with absolute quaternion scalar at
or below `Float.ulpOfOne` are rejected because the direction is ambiguous.

Check `sample(_:)` after blending and before publishing the pose. It returns
nil on a failed limit. Keep the last accepted pose until a new one passes.
The opposition replay checks an invalid distal reset at tick 394 and then
resamples the unchanged grip. These checks apply to sampled poses only.

### One or two simultaneous contacts

Use `SkeletalBody.Contact` for an authored palm or other landmark on a rigid
two-link limb. Supply the point to reach in skeleton space, the **owning
joint's** desired rotation (unit quaternion in XYZW order), and the bend
direction in the same space. The landmark axis alone cannot specify roll.
The body converts the point to a joint target using the rotated local offset.

```swift
guard let request = SkeletalBody.Contact(landmarkID: palmID, target: handlePoint,
        orientationXYZW: wristRotation.vector, bendDirection: elbowDirection),
      let held = body.fitting(pose, contacts: [request],
        positionToleranceMetres: 0.003, angleToleranceRadians: 0.001)
else { return pose }
return held
```

For a two-handed hold, submit both contacts together. Each chain drives
the owning joint and its two immediate ancestors. Neither driven root may
be an ancestor of the other tip. Both final point and angular residuals
must meet the supplied finite, nonnegative tolerances (angle at most π).
An invalid, dependent or missed request returns nil without changing the
input pose. This includes clamped reaches outside tolerance. Keep the
accepted pose and object ownership separate from a proposed reach.
Recompute moving targets each tick. Blend acquisition and release outside
the fit and measure contact again on any subsequently modified pose.
The final candidate must pass any bound joint limits. This kinematic fit
does not check collision, finger closure or grip strength.

Run `swift test --filter 'SkeletalBodyTests|SkeletalContactTests'` for the analytic two-segment
case and refusal controls. The release replay uses the original diagnostic
figure, 15 segments totalling 70 kg and four palm and sole landmarks.

```sh
python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal \
  DemoArgumentsTest.test_rig_retarget_preserves_root_and_contacts
```

Check the stairs at both leg lengths and repeat the longer take at half
speed. `massHeight` is the initial vertical centre coordinate. `massStep`
is the maximum movement between adjacent samples, limited to 0.09 m.
`supportOffset` is the maximum horizontal distance to the nearest planted
sole projection over supported samples. It measures neither the support
polygon nor dynamic stability. `landmarkError` compares the planted sole
with the contact target and the palm with its existing transformed offset,
with a 0.00001 m limit. `bindingP99MS` includes evaluating globals, centre
and markers, limited to 0.25 ms in the lab. Report this separately from the
session update and GPU timings. All previous contact and deformation gates
still apply. This is offscreen diagnostic evidence only.

### Projected support margin

Call `sample.supportMargin(contacts:)` with 3 to 64 finite contact
points in the sample's local Y-up metre frame. Use only active surface
contacts. The query projects along Y onto XZ and constructs the convex
hull, so input order, duplicate samples and interior points do not
change the result. A missing or degenerate contact area returns nil.
An airborne character needs a separate motion policy.

The result is the shortest distance in metres from the projected mass
centre to the polygon boundary. Positive values mean inside, zero on
the edge and negative outside. Two planted feet can support a projection
between them even when it lies outside either sole alone. Treat this
as geometry. The projection ignores differences in contact height,
forces, momentum and friction. A negative distance while stepping
does not by itself imply a fall.

The rig replay uses all 16 bottom-ring points per planted boot after
pose fitting. It reports `minimumSupportMargin`, `maximumSupportMargin`,
`outsideSupportFrames`, `singleSupportFrames` and `doubleSupportFrames`.
Frame counts include half-tick samples during slow playback. The stairs
course has ten 32-tick swings with planted endpoints, giving 310 single
support frames at normal speed and 630 at half speed. `supportP99MS`
times the hull and distance queries, including the moving summary update
on accepted ticks, with a 0.25 ms limit. These
measurements do not change playback, the root trajectory or contact IK.

### Velocity and support

Use `sample.supportMargins(contacts:velocityXZMetresPerSecond:legLengthMetres:gravityMetresPerSecondSquared:)`
to compare the projected centre with the extrapolated centre on the same
contact hull. The [Hof, Gazendam and Sinke model](https://pubmed.ncbi.nlm.nih.gov/15519333/)
uses horizontal position plus horizontal velocity multiplied by
`sqrt(leg length / gravity)`. The result contains the two signed distances
`projected` and `extrapolated` in metres. Positive means inside the current
support area for that point. Supply finite XZ velocity relative to the
support surface and finite, positive leg length and gravity. Invalid
arguments or a degenerate hull return nil.

For the stationary lab course, use both leg segments added together,
9.81 m/s² and the fitted mass-centre displacement since the previous
accepted tick divided by 1/60 s. Sample zero seeds the first difference.
Start a fresh history after a reset, teleport or rig replacement. Account
for any origin shift before differencing positions. Half-tick previews
never update or contribute to the `movingSupport` summary.

The report covers 480 intervals for the original take and 576 for an
extended course. `outsideTicks` counts negative extrapolated margins.
`projectedInsideOnlyTicks` counts the subset whose ordinary projection
is inside or on the edge. `minimumMargin` records the most negative signed
distance and `minimumTick` its first occurrence. `meanExcursion` averages
distance outside over all intervals, including zero for inside points.
Compare these fields at equal simulation ticks across the normal and
slow runs below. Keep them separate from per-frame static measurements.

This inverted-pendulum estimate omits the next foot placement, contact
forces, variable pendulum length and angular momentum. Use it to flag
motion for review, especially on steps and ramps. It cannot certify
balance or determine whether the character will fall.

### Optional weight transfer

Compare the same stair take with and without the correction. Repeat with
`--long-legs` and with `--slow --fixed`. The native `--rig-lab` also accepts
`--weight-shift` on the level, ramp and stairs courses.

    demo=.build/release/aegis-demo
    "$demo" --rig-clip-check --locomotion --course stairs --volume
    "$demo" --rig-clip-check --locomotion --course stairs --volume --weight-shift
    python3 -B Scripts/test-demo-arguments.py "$demo" --with-metal -k test_rig_weight_shift

`SkeletalBody.Sample.weightShift(toward:swingPhase:maximumMetres:)`
returns a displacement in the horizontal plane of the sample. Supply
the stance target in that frame and the opposite foot's normalized swing
phase in 0...1. A zero cap disables transfer. Nonfinite inputs, a negative
cap or a phase outside that interval return nil. The correction approaches
the cap smoothly and fades to zero with zero slope at both endpoints.

For a take with lateral pelvis motion, the overload with
`authoredOffset:` accepts the current blended displacement from neutral
in the same coordinate frame as the stance target. It subtracts only
the component along the requested shift. Orthogonal or opposing movement
does not increase the request, and a fully supplied shift returns zero.
Pass the displacement of the current pose, not a frame-to-frame velocity.
The lab uses this overload on its turn and sidestep, rotating the local lateral
offset by the current root heading before evaluating the correction.

The lab measures the fitted pose, aims toward the centre of the planted
boot and converts the displacement to the pelvis parent's frame. It
applies at most 45 mm to the authored pelvis and refits both legs once.
If the proposed fit misses either sole, it keeps the initial fit and
increments `rejectedWeightShifts`. Double support has no correction.
The root and previous samples never receive the displacement.

`meanSingleSupportExcursion` averages the distance outside the projected
support area across all single-foot frames, counting inside frames as
zero. The stair regression requires at least 10% improvement over the
matched control, no worse minimum margin, zero rejected shifts, identical
root and contact counts, and the existing contact and continuity limits.
Both assisted stair modes must also keep the mean and peak extrapolated
excursions at or below the unassisted values at both playback speeds.
`maximumPelvisShift` is in metres. This is kinematic assistance only.
No force or dynamic balance model is implied.

### Optional double support

    .build/release/aegis-demo --rig-clip-check --locomotion --course stairs --volume --weight-shift --double-support

Use `--double-support` with `--weight-shift` on the same extended courses
in the native lab or replay. The default and weight-shift-only schedules
remain available. `SkeletalBody.SwingWindow` takes a step duration, lift-off
time and touchdown time in one caller-selected unit. Sample with elapsed
time relative to the start of the step. Finite samples up to lift-off
return zero and those at or after touchdown return one. Nonfinite samples
return nil. Use the phase for the entire foot trajectory, including its
height, orientation and contact state.

The lab reserves three ticks at either end of each 32-tick step. Adjacent
steps therefore share six ticks of double support. Both boots must stay
planted throughout that interval. Walking, pivoting and sidestepping
use the same timing. The ten swings yield 250 single-foot frames at
normal speed and 510 at half speed. The replay checks the contact
schedule separately and measures the boot rings against the ground.
On the ramp this variant lowers the authored pelvis by one additional
millimetre to keep the downhill knee within reach. With `--reaction`,
the ten footfall events move three ticks earlier to match actual sole
landings. The reach, release and shoulder impact retain their timing.

`minimumSupportTick` identifies the first sample at the worst signed
margin and may include a half tick. `meanSupportExcursion` averages
distance outside the support polygon across **all** frames, including
zeros. Compare the same course, proportions, cadence and camera against
weight shift alone. The stair regression requires at least 10% lower
peak and mean excursion, the same root and frame count, and all existing
foot, hand and continuity checks. The existing motion limits still apply.

During straight walking the lab multiplies the supplemental pelvis shift
by `SwingWindow.accelerationPreservingScale`. Compressing a displacement
profile from 32 ticks to 26 multiplies its second time derivative by
(32/26)². Scaling the displacement by (26/32)² cancels that factor for
a fixed profile at equivalent phases. The full swing keeps a scale of one.
The turn and sidestep retain their authored travel adjustment. Moving
stance targets and subsequent leg fitting can still change acceleration.

On the two diagnostic stair rigs with both assists, the regression also
requires at least 23% lower mean and 6% lower peak extrapolated excursion
than unassisted playback, with at most 205 outside ticks out of 576.
These are fixture regression limits. Reducing the distance outside the
support area can still increase the number of ticks outside it.

### Planar shadow history control (#10)

The unshadowed storefront diagnostic reports `correctionMethod` as
`planar-lighting-2x-v1`. Both candidate histories opt into this package-only
mode. The public local correction default, raw and masked controls do not.
On an affine depth footprint, constrain reconstructed RGB to the current
Hermite-filtered color within 0.25% or 0.0001 per channel, whichever is
larger. Keep alpha. Reject sky and discontinuities from this extra path.
Cuts still bypass correction. The pass allocates no extra textures and
does not change MetalFX history. It can reduce temporal detail on steady
textured planes too. It is unsuitable as a general motion classifier.

Run the release demo with
`--rig-clip-check --locomotion --course level --study --storefront --snapshot-skin --skin-shadow`,
then repeat with `--volume`. Check the JSON verdicts separately from exit
status. On M1 Max the ordinary and masked histories still failed. With
unchanged signal and sample counts, corrected residuals fell from 43.91%
and 44.37% at 0c406831 to 19.36% and 19.49% against the existing 20%
limit. A wider bilinear clamp failed at 23.10% and 23.23%. Whole-frame
mean error rose from about 0.00524 to 0.00536, within the existing limit.
Actor and reveal errors decreased slightly. Candidate command medians
were 10.04 and 5.71 ms versus 5.34 and 8.92 ms previously. These short
offscreen observations do not establish a cost advantage, sustained
cadence, stability on unseen views or performance on another device.


With `--skin-shadow`, `shadow-guided-planar-2x-v2` also uses the posed
shadow map on the same command. On a planar footprint, compare projected
visibility at the output center and four current input taps. Weight taps
by squared visibility agreement. Keep the original estimate on uniform
coverage or insufficient support. This costs up to five additional depth
comparisons and four color reads per eligible pixel, without another map
or history allocation. The ordinary and masked controls do not use it.

On the same M1 Max fixture, require both corrected ratios below 10% for
this comparison, alongside the original 20% verdict and image checks.
Across 2,531 matched observations per mode the ratios fell to 8.02% and
8.08%. Native coverage, baseline, masked and reset residuals matched
7d8f0629. Mean error on currently shaded pixels also decreased from
0.00906 and 0.00905 to 0.00877 in both cases. This offscreen test does
not qualify other receivers, camera paths, devices or frame rates.
