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
edges, 16 explicit character-local spherical body proxies, 1–4 substeps
and 1–8 projection iterations. Configure finite local bounds, speed cap,
per-substep velocity damping, full/reduced iterations and frozen
stretch/penetration tolerances. At most 65,536 constraint projections and
262,144 collision projections run in one patch update (excluding
post-substep residual measurement). Supply a fixed tick interval in
0.000001...1/15 seconds and a bounded combined gravity/wind acceleration
in skeleton-space metres per second squared. The game allocates actor
and upload budgets separately.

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
targets during substeps; free points integrate capped velocity, distance
corrections and explicit proxy projections. Only free points are checked
against spheres (pins are author-owned attachments). Reduced detail lowers
solver iterations but does not skip pin refresh or collision, and the
existing state is retained when changing detail. A reset/teleport
explicitly replaces the current state with the new skinned pose and
zero velocity.

The result reports maximum absolute distance error and proxy penetration
from attempted substep solves plus projection counts. Failed residual
limits replace the state with current skinned fallback; this does not
claim the fallback is collision-free. Unrepresentable state or malformed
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
