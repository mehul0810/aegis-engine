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
* Use `sample(for:facial:detailWeight:)` as an optional CPU reference:
  combine admitted sparse deltas on a copy of the rest geometry, reconstruct
  the changed normal and orthogonal tangent where available, validate the
  resulting `SceneMesh`, then return the ordinary `SkinBinding`. Pass that
  binding + the **same** pose to the existing serial
  `SceneRenderMesh(identifier:skin:pose:)` initializer. This path currently
  targets bounded lab meshes. It does not upload a GPU morph buffer or blend
  normal maps in the renderer. In this reference, tangent reprojection is
  approximate; authored tangent corrections and a GPU reference comparison
  are separate work.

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

Weights-only work is proportional to admitted driver count, independent
of vertex count. The CPU mesh sample allocates bounded per-vertex scratch,
copies the affected mesh and checks all output triangles. No change in
renderer, GPU memory budget or frame-time target is claimed.

## Verification still needed

`Tests/Unit/PoseCorrectivesTests.swift` supplies original numerical
fixtures for directional bend and expression combinations, quaternion sign,
detail ramps, interruptions/neutral, wrong rig, malformed input, sum
budgets, and invalid corrected topology. These fixtures have **not been
executed** in this cloud draft, at the owner's instruction.

For completion of #190, first run the focused unit target on a supported
Mac and a clean release build. Then integrate the output into the real
GPU skinning and material/normal-map path; validate an independently pinned
consumer with rights-cleared shoulder, elbow, smile and brow references.
Freeze separate silhouette, joint-volume, wrinkle visibility and transition
error budgets, reproduce matched poses and camera/lighting changes, and
record CPU/GPU p95 and memory against ordinary skinning. Inspect actual
rendered poses at close and gameplay detail and confirm no discontinuity
during a cut, interruption, return to rest or adaptive detail transition.
Do not close the issue or promote the capability until scoped evidence,
including physical measurements under #5, meets the qualification contract.
