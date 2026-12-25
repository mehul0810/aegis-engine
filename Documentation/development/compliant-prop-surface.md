# Bounded visual deformation of an ordinary compliant prop (#77)

CompliantProp already provides a bounded one-axis kinematic collider
and an exact damped displacement response. Its documented displacement
is available to drive a consumer-authored visual deformation, but that
class does not change collision shape. The existing SceneRenderMesh
one-hop vertex target path renders continuous geometry blends.
CompliantPropSurface connects these paths for an ordinary authored
compressible surface, such as a seat cushion or flexible fabric panel.
No changes to breakable assemblies, collision thresholds, injury,
weapons, damage systems or physics solver are introduced.

Supply one uncompressed mesh, one compatible compressed endpoint mesh,
distinct render IDs, optional authored pinned vertices, full compression
distance and frozen maximum vertex displacement, minimum projected
triangle area ratio and logical mesh-byte limits. Both meshes must match
indices, UVs, submesh/material table and vertex count; normal-mapped
vertex blends remain outside the existing renderer contract. Pinned
vertices must be exactly unchanged. Corresponding normals must lie in
the same positive hemisphere; every vertex displacement must fit the
authored local budget.

Two valid endpoints can still collapse during interpolation. For each
triangle the cross product of linearly interpolated edges, projected
onto the initial face normal, is quadratic in the interpolation
weight. The admission gate checks its minimum over the whole unit
interval (endpoints and any interior minimum); refuse orientation
inversion, collapse or excessive compression of projected area.
This is a conservative authored local-surface gate, not collision
shape validation or self-intersection proof. It runs once before
registration, not per frame.

Register source and target with the existing snapshot renderer. After
a successful physics tick, the consumer chooses its actual accepted
nonnegative compression measurement in metres. Call the instance
method on a matching render instance to produce the existing bounded
vertexBlend weight. Invalid or out-of-range values reject. Choosing
deformationEnabled false gives weight zero, preserving the instance's
other identity/transform values. A separate rigidFallback registration
omits the target mesh entirely on a cheaper supported route. The
consumer owns registration replacement, physical authority, actual
collision shape, resource retirement and temporal invalidation.

This feature supplies no new physical solver or contact-generation
logic. It does not alter CompliantProp's kinematic collider or the
gameplay state when a visual tier changes. The consumer owns the
meaning/direction of compression and how its collision approximation
fits that asset; do not infer forces, damage or physical fidelity from
the visual surface. No new game content is included.

Regression sources cover admissible compression, existing vertex blend
integration, rigid fallback, pin/displacement/normal budgets, logical
resource caps and a triangle whose individually valid endpoints collapse
between samples. Only static diff checks have been performed for this
draft; no tests/builds or hardware measures.

Independent pinned ordinary prop assets, accepted collision approximation,
visual deformation and recovery envelopes, layer/self-collision,
native displayed deformation and retirement/performance evidence remain
open in #77. Existing authored breakable assembly qualification and
physical deformation systems are unchanged. No maturity promotion.
