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
there is no automatic material, topology, layering or self-collision.

Regression sources include moving pins and reduced/full iteration
continuity, reset, impossible stretch/collision constraints, fallback and
subsequent recovery, malformed input and disconnected topology. No
tests/builds have been run for this draft.

Remaining qualification under #81: independently authored hair cards and
layered garments, dynamic proxy and self/layer collision correctness,
near/far visual transitions, native upload and pressure/unload lifetime
evidence, frozen physical quality/performance budgets in independently
pinned games. No production qualification or capability promotion.
