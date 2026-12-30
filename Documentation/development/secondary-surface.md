# Bounded pinned secondary surface constraints (#81)

The existing [RigSecondary](skinned-mesh.md#original-clothed-surface-study)
diagnostic uses two damped controls and a near/far refresh cadence for
a hair fringe and jacket flap. SecondarySurface adds an opt-in
character-local pinned distance-constraint solver for an authored guide
or garment patch using the actual existing SkinBinding palette for
animation-driven pins and fallback.

Supply a skin binding and a selected particle table (indices of distinct
vertices in its existing bind mesh). Mark at least one vertex pinned and
one free. Supply undirected local particle edges; rest lengths come from
the bind mesh. Reject invalid/duplicate indices, coincident endpoints and
any detached island before creating the mutable simulation. Edge
projection order is canonical. A guide may be a chain; a garment may
include multiple authored triangle edges or distance braces. No morphology
or topology changes are inferred, and consumer geometry remains external.

Bound each patch to 256 skeleton joints, 512 particles, 2048 distance
edges, 16 total character-local spheres and capsules, 1–4 substeps
and 1–8 projection iterations. Configure finite local bounds, speed cap,
per-substep velocity damping, full/reduced iterations and frozen
stretch/penetration tolerances. At most 65,536 constraint projections and
262,144 collision projections run in one patch update (excluding
post-substep residual measurement). Supply a fixed tick interval in
0.000001...1/15 seconds and a bounded combined gravity/wind acceleration
in skeleton-space metres per second squared. The game allocates actor
and upload budgets separately.

Use the per-particle `advance` overload with `capsules` for articulated
contacts. Supply the previous accepted and current segment endpoints in
the affected particles' frame, a positive radius and a nonempty particle
range. The solver bounds all four endpoints, the radius, the range and
the combined proxy count before a reset or update. Omit the previous
endpoints for a static segment or the first pose after a discontinuity.
The caller owns these endpoints alongside its staged pose.

Each substep interpolates both endpoints, then projects free particles
against the finite segment including its round caps. A collapsed segment
acts as a sphere. A point exactly on the axis uses its prior side relative
to the moving segment, with a deterministic perpendicular for a tie.
At collapse use the midpoint velocity to avoid choosing an arbitrary end.
Capsules follow spheres in input order. Residuals include every relevant
proxy after all corrections. The default overload samples substep ends.

Pass `sampling: .swept` on the per-particle capsule overload to check
linear paths from the last substep through the current candidate. This
also checks authored separation pairs. Use a collapsed capsule for a
moving sphere. The original sphere list keeps its endpoint behavior.
Pairs and collapsed capsules use a relative line against a sphere.
Translating capsules use the same exact check when the closest point
stays on the shaft or on a single end cap throughout the interval.
For moving segments, first reject clear bounds. A quadratic bound on the
cross product can prove a rotating line stays clear even when its endpoints
cross a tangent plane. Otherwise advance the separating plane up to
12 times per candidate. Slide relative to the material point at contact.
An initially coincident point has no incoming side and uses the existing
endpoint projection. Use reset for discontinuities.

The solver checks the corrected path again at the end of each substep.
An inconclusive final search sets `unresolvedSweep` and restores the
skinned fallback. A projected contact and an unresolved path are distinct.
`maximumSweepCorrectionMetres` measures the largest swept end correction.
The penetration tolerance also bounds any remaining swept correction.
The iteration limit and contact visits bound work even on near-tangent
paths. This mode has no triangle or curved-path guarantee.

Optionally declare up to 2,048 unordered unique particle separation pairs
when constructing the surface. Each pair has a finite positive minimum
distance in metres, no greater than the configured local bound, and at
least one free endpoint. This supports author-selected folded guide or
layer contacts within a patch, with canonical projection order and no
unbounded all-pairs search. Each pair charges one collision visit per
iteration (at most 65,536 additional visits per update), and its residual
contributes to maximum penetration at every substep. Pins never move.
Authoring must avoid inconsistent rest-distance and separation constraints;
infeasible configurations use the existing skinned fallback. This is
particle-level contact, not continuous triangle collision, broad-phase
discovery, or contact between separate surface instances.

The advance method skins the selected vertices from the accepted pose
using their original joint weights. Pins follow interpolated animated
targets during substeps. Free points integrate capped velocity, distance
corrections and explicit proxy projections. Only free points are checked
against body proxies (pins are author-owned attachments). Reduced detail lowers
solver iterations but does not skip pin refresh or collision, and the
existing state is retained when changing detail. A reset/teleport
explicitly replaces the current state with the new skinned pose and
zero velocity.

The result reports maximum absolute distance error and remaining pair or
proxy penetration after each attempted substep, plus visit counts.
`peakPairOverlapMetres` and `peakProxyOverlapMetres` measure the largest
overlap just before each kind of correction. `peakCapsuleOverlapsMetres`
breaks out capsule peaks in input order. A visit can require no
correction, and a corrected contact can leave zero residual. Both peaks
are zero on reset. Failed residual limits replace the state with current
skinned fallback. The fallback may still intersect. Unrepresentable state or malformed
inputs throw without replacing the previous state. The consumer can
discard a speculative value copy when its fixed-step gameplay is refused.
The posedPositions property is skeleton-space output in the particle-table
order; apply it to the corresponding already posed geometry, not a bind
mesh that will be skinned a second time. Mesh normals, card/mesh upload,
renderer resource lifetimes and display are consumer responsibilities;
there is no automatic material, topology, layering or self-collision discovery.

Regression sources include moving pins and reduced/full iteration
continuity, reset, impossible stretch/collision constraints, fallback and
subsequent recovery, malformed input and disconnected topology. See
[SecondarySurfaceTests](../../Tests/Unit/SecondarySurfaceTests.swift).
The [moving figure](skinned-mesh.md#individual-strands-and-two-cloth-layers-on-the-moving-figure)
uses the same solver in the head and chest frames.

Remaining qualification under #81: independently authored hair cards and
layered garments, dynamic proxy and self/layer collision correctness,
near/far visual transitions, native upload and pressure/unload lifetime
evidence, frozen physical quality/performance budgets in independently
pinned games. No production qualification or capability promotion.

## Driving a linear skin

After a successful step, call `linearControl(at:for:radii:)` with the
free particle index, the exact accepted pose and the bind-space radii in
metres. The result maps its displacement through the inverse of its
weighted linear skinning transform. An outdated pose, a pinned point, a
determinant magnitude at or below 0.000001, a matrix 1-norm condition
number above 10,000, a falloff that includes a pin or an excessive
correction returns nil. On fallback, omit the correction and use the animated mesh.

Build one [SkinContour](../../Sources/Core/SkinContour.swift) per
affected region with up to 32 controls. Use disjoint falloffs when
centres need to follow the guides exactly. Pass the contour to
`SceneSnapshotRenderer.applyPortrait` for the corresponding garment,
hair or exposed body ID. Validate the resulting triangles and coverage
under motion. The guide residual measures the sampled points only.
Dual-quaternion deformation needs a different mapping.

## Local strand and layered fold study

Run `.build/release/aegis-demo --rig-clip-check --surfaces` on a Metal Mac.
Optionally set `AEGIS_WEATHER_EVIDENCE_DIR` to an empty directory for the
640 × 360 early, loaded and frozen-normal frames. This isolated rig study
leaves the locomotion character's two guide controls unchanged.

Use `SecondarySurface.advance(pose:seconds:accelerations:proxies:detail:reset:)`
to provide one total local acceleration per particle in authored order.
Include pins. Count mismatch, nonfinite loads or magnitude above 1,000
m/s² fail before integration. Uniform acceleration retains its original API.

The study drives a moving seam for 60 ticks at 60 Hz. Six independent
six-node chains respond to differing lateral and depth loads. Each sheet
uses five columns and six rows. Four substeps run eight iterations each
for 30 ticks, then six. Reject fallback, edge error over 0.7 mm or contact
penetration over 0.1 mm at any substep. Compare authored gaps of 3 mm
between adjacent strands, 26 mm across a pleat and 7 mm between paired
layer nodes with a run omitting all separation constraints. Check layer
order at matching nodes and repeat the loaded pose exactly.

At ticks 12 and 36, build diagnostic meshes from posed points. Render
individual chains as widened strips and leave the final outer row out of
the render mesh to expose the lining. Recompute area-weighted normals per
sheet. At tick 36 require at least 100 red-channel changes of three code
values or more for each comparison against the early pose, the identical
geometry with rest normals and the loaded pose with hair removed.
This is discrete particle contact for named pairs. Segment crossings,
arbitrary triangle contact, true fibre shading, continuous uploads,
actor scaling and production performance remain unverified.
