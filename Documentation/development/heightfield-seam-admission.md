# Streamed heightfield seam admission (#78)

`HeightfieldTile.seam(across:to:)` measures matching emitted boundary
vertices using each tile's mesh and declared local world origin. A caller
can invoke it on prospective resident neighbors **before** committing the
new window. It performs no mutation and no new mesh or border allocations.

The CPU query accepts complete adjacent equal-detail edges and 2:1
boundaries already stitched by `transitioning(edge:toCoarser:)`. It ignores
unused odd boundary vertices on a stitched edge. Misaligned X/Z coordinates,
unmatched indexed edge counts, collapsed world-grid increments and
non-finite arithmetic return nil; consumers should retain their existing
window or nonresident block on failure. Exact local X/Z comparison is
deliberately conservative, including when very large world positions
reduce floating-point precision. Horizontal positions use local origins
in metres. Vertical difference is computed in the first tile's local
frame, respecting different vertical origins.

The report gives the count of compared vertices and maximum height and
shading-normal differences. Both borders are piecewise linear along
matching X/Z segments; comparing endpoint height differences bounds the
geometric height difference along the seam. The report does not validate
geometric face normals, lighting or GPU output. Consumers choose their
own frozen workload tolerances and must compare both error fields before
admission. The loop is bounded by the existing tile's indexed geometry
limit; world extent remains game-owned.

Regression source covers equal-detail seams with different vertical
origins, a stitched mixed-detail edge, unstitched detail rejection,
misalignment, collapsed world coordinates and differing halo normals.
It does not qualify simultaneous multiple-transition corners, authored
road cooking, physical contact, navigation, residency failure recovery or
rendered crossing at scale. Build and test execution and independently
pinned physical evidence remain outstanding. No capability level changes.
