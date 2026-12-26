# Pose-space corrective shapes and wrinkle controls

Issue [#190](https://github.com/mehul0810/aegis-engine/issues/190) |
Implementation candidate; **not qualified**.

The opt-in `AegisCore.PoseCorrectives` binding evaluates game-authored
corrections from the same `Skeleton.Pose` and optional
`FacialPerformance.Sample` already used by the character path. It has no
animation clock, no implicit anatomy model, and no new rendering dependency.
Do not replace the ordinary skinning path or upgrade capability status on the
basis of this API.

## Authoring and sampling

* Author each corrective target in the owning skin's rest-space vertex order.
  Deltas are sparse, expressed in metres for positions and unitless normal
  offsets for shading. Mesh topology, UVs, material slots, skin influences
  and skeleton binding remain unchanged. Joint rotations use the joint's
  **local** (parent-relative) quaternion, not world orientation.
* Each target has a stable game-defined ID, up to four different drivers,
  and independent geometry and wrinkle strengths in `0...1`. A wrinkle-only
  target uses zero geometry strength and no vertex deltas. A shape-only
  target uses zero wrinkle strength.
* A driver is a joint-local rotation peak and angular radius (radians), or a
  normalized face-channel peak and radius. Rotation distance is the shortest
  quaternion arc, so equivalent quaternion signs have identical results;
  the radius must exclude rest. Facial brow is signed; other face channels
  are in `0...1`. Missing facial samples are neutral. The open support is a
  smoothstep window from zero at its boundary to one at the peak. Combining
  driver windows by multiplication allows a target to respond to a specific
  combination, not simply to any one active driver.
* Use `weights(for:facial:detailWeight:)` for the lightweight control path.
  It returns **every** target in ascending ID order, including zero weights.
  Consumers associate wrinkle map channels with the same IDs and write
  zero weights on return to neutral. The source skin is bound immutably;
  do not reuse authored vertex deltas or skeleton IDs across incompatible
  rig/mesh layouts.
* Use `sample(for:facial:detailWeight:)` as an optional CPU reference.
  Combine admitted sparse deltas on a copy of the rest geometry,
  reconstruct the changed normal and orthogonal tangent, validate the
  resulting `SceneMesh`, then return the ordinary `SkinBinding`. The
  `SceneRenderMesh(identifier:skin:pose:)` CPU trace accepts standard
  geometry only. Use the same pose with the returned standard binding.
  For a trusted fine-detail skin, use
  `PoseCorrectives.sample(for:facial:detailWeight:trianglePolicy:)`
  and the multipart renderer below. Both sampling paths reject flipped
  triangles on active edits. Tangent reprojection is approximate.

Caller sets a finite detail fade (`0...1`) per actor. At zero geometry weight
the exact original binding is returned, with no corrected vertex copy.
Weights have no previous-frame state, so seeking, interruptions and neutral
poses cannot retain the preceding correction. Drive detail transitions
with a continuous ramp in the caller's simulation clock; a sudden caller
change still produces a sudden weight change. No camera-dependent detail
policy is added to Core.

## Bounds and failure behavior

The version of this reference accepts at most 256 skeleton joints, 32
targets, 4 distinct drivers per target and 32,768 total sparse delta entries
within the existing 4,096-vertex mesh contract. Caller-specified budgets may
lower these limits. Target IDs and vertex entries within each target must
be unique; driver joints must exist; invalid quaternions, nonfinite values,
neutral-overlapping activation windows and invalid indices are rejected.

Admission sums the worst-case weighted position displacement and normal
delta lengths across all targets touching each vertex. Position budget is
caller-defined and at most 0.5 m for this reference; total normal delta is
capped at 0.5. These conservative caps prevent an arbitrarily large summed
delta but are **not** proof of plausible anatomy, volume preservation, or
lack of intersections. Degenerate triangles or invalid shading bases reject
the whole corrected mesh rather than replace a valid binding. Callers may
fall back to the original skin (or retain a last valid reference). No
physical collision data or gameplay state is changed.

## Using a fitted portrait

Build the programs **after** all topology, stitch, influence and material
edits. Pass them to the [portrait rig](../../Sources/Render/PortraitRig.swift)
by mesh identifier. An exact match of skeleton ID, ordered joints,
influences and mesh (including material data) is required. Across the
whole actor the renderer accepts up to 32 targets and 32,768 sparse entries,
with a summed displacement bound of 25 mm per vertex. Geometry can affect
the face, exposed skin and garments. Attachments retain their own fit.

For authored expression lines use one optional `PortraitRig.FaceCreases`.
Supply linear RGBA8 depth masks in the existing increasing-UV chart, at
most 1,024 by 1,024. Supply one to four unique target IDs in channel order.
A black texel leaves the procedural response alone. White supplies full
depth before the target's wrinkle weight. Alpha is the fourth depth.
Every face target with a nonzero wrinkle strength must have a channel.
Every channel must be used. Several face partitions may address the same
channel. Give matching boundaries the same drivers and strengths. Only
face targets can request a mask.

```swift
let creases = PortraitRig.FaceCreases(masks: rgba, targetIDs: [smileID, frownID])
let fit = PortraitRig(anatomy: head, regions: regions, atlas: atlas,
                      correctives: programs, creases: creases)
// Check both optional results before constructing the multipart renderer.
// Between completed frames, use the same transforms for both calls.
try renderer.applyPortrait(expression, skeletonPose: pose, detailWeight: fade,
                           condition: weather, contours: contours)
let stats = try renderer.encode(snapshot: snapshot, viewIdentifier: view,
                                pass: pass, frame: frame, multipartPose: pose)
```

Expression drivers use the raw channels of `expression.sample`, as in the
CPU reference. A pressed lip can keep the mouth closed during a nonzero
jaw cue. Unilateral lid closure and squint also operate independently of
the authored blink. Avoid moving attachment rims or crossing a lip seal.

The renderer evaluates facial landmarks first, applies sparse offsets to
the posed face or neutral body, then applies body and garment contours.
The final skeletal deformation uses the usual Metal pass. Winding for
face corrections is measured against the same expression. This preserves
the motion already present in the eyelids and jaw. A rejected update leaves
the last complete geometry, material weights, weather and required pose
intact. A different pose at encode is rejected before acquiring a frame
slot. A pose is identified by its skeleton ID and ordered local transforms.
Keep IDs unique across rig layouts.

Set `detailWeight` to zero to clear the additional offsets and masks while
retaining the pose check. The expression-only call also clears the pose
requirement. Omitting a contour clears that layer alone. Active corrective
offsets still apply. The renderer with no programs or masks remains the
cheapest fallback. Recreate the renderer without the masks to release
their texture reservation once the old renderer and frames retire.

Weights-only work scales with driver count. Active geometry uses bounded
per-part scratch and the existing rest buffers. Include sparse CPU data
and scratch separately from logical GPU bytes. The mask adds one texture
and its full mip chain to the texture, byte and shared residency budgets.
[Portrait.metal](../../Shaders/Geometry/Portrait.metal) takes one additional
filtered sample on faces with active weights. It retains the stronger of
analytic and mapped occlusion and relief, fading unresolved folds. There
is no extra draw, mesh copy on the GPU or new asset format.

## Woven garments

Opt in on a copy of the [portrait rig](../../Sources/Render/PortraitRig.swift)
before constructing the renderer. Each selected ID must already be a
`.garment` region with a `.fiber` material. A missing or incompatible ID
rejects the whole table. Unselected parts retain the original finish.

```swift
guard let weave = PortraitRig.WovenFabric(threadSpacingMetres: 0.0008,
    relief: 0.8, sheen: 0.55, wetDarkening: 0.36),
    let dressed = rig.fittingFabrics([jacketID: weave])
else { return }
```

The table replaces any previous selection. Use `rig.fittingFabrics([:])`
to clear it. The original rig and existing renderers remain unchanged.
Set spacing between 0.25 and 3 mm in the neutral mesh, relief and sheen
from zero to one and maximum wet darkening from zero to 0.65. Larger
world scale also scales the weave. Keep the garment near the actor's
local origin. The procedural pattern clamps each bind coordinate to
±32 m. It is intended for metre-scale clothing. Relief zero removes the
fine weave. Sheen zero removes the nap. Broad folds and dye variation
remain. The key and sky carry the nap response. Local lights use the
rough substrate. See the [shading decision](../adr/0279-woven-fabric.md).

Advance one `CharacterSurfaceState` per actor on accepted ticks. Pass
that state to `applyPortrait`, including while sheltered. Wet yarn
darkens and loses sheen as the fabric channel builds. Passing a fresh
state resets that history. Colour, alpha coverage and shadow rejection
still sample the original texture. The weave changes no garment fit,
contact, solver state or collision geometry.

## Reproduce the local checks

```sh
swift test -j 2 --filter 'PoseCorrectivesTests|PortraitRigTests|SkinSeamTests'
python3 Scripts/compile-metal-shaders.py
swift build -c release -j 2
```

The [numerical fixtures](../../Tests/Unit/PoseCorrectivesTests.swift)
compare a 36 mm section under a 60 degree bend, half detail, return to
rest and inverted fine triangles. The [Metal controls](../../Tests/Rendering/PortraitRigTests.swift)
exercise the fourth channel, shadows, interrupted detail, wrong transforms,
resource denial, rejected garment edits and recovery. These synthetic
tests establish response and failure behavior. They do not certify the
shape, skin quality or volume of an authored person.

For [#190](https://github.com/mehul0810/aegis-engine/issues/190), retain
matched silhouette, volume, moving-light, wrinkle, cut and interruption
checks, CPU/GPU p95 and memory against ordinary skinning on each intended
actor. The independent consumer pin, physical measurements under
[#5](https://github.com/mehul0810/aegis-engine/issues/5) and artistic
review are separate qualification requirements.
