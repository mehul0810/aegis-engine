# ADR 0284: Reduce eligible static panels during offline asset cooking

## Decision

For [#6](https://github.com/mehul0810/aegis-engine/issues/6), allow the
existing static compiler to derive one optional geometry level. The
choice belongs to the caller. File contents cannot enable it. Keep
the ordinary parser, input budgets, material table, standard mesh
validation and output containers. Give the manifest build a distinct
compiler binding so cache reuse cannot silently change the selected level.

[The reduction](../../Sources/Assets/StaticMeshPlanarLOD.swift) considers
four consecutive triangles in one submesh. They must use the same centre
exactly once each and exhaust its references across the entire mesh.
Require a single oriented ring with four distinct corner indices. Position
and UV at the centre must be exact midpoints on both diagonals, including
recovery of each endpoint by subtraction. Normals and optional tangent
frames must be constant. Widen before subtraction when verifying area.
Use the diagonal starting at the smallest ring index only when that edge
is absent from the input and earlier replacements. Reject invalid geometry.

These constraints preserve the planar boundary, winding and affine UV
field. Avoid welding material or UV seams, reordering other triangles,
or exposing a tessellation choice as an engine-wide setting. Keep the
relative order of retained vertices including unused vertices. Count
incidence and edges once, then examine at most three possible centres
per triangle, with a fixed four-edge search. Space scales with the
existing bounded vertex and index counts.

## Validation and limits

[Unit cases](../../Tests/Security/StaticMeshPlanarLODTests.swift) exercise
seams, repeated centres, competing diagonals, normal and tangent changes,
rounding, opposite winding and the full index budget. The
[CLI check](../../Scripts/test-static-gltf-compiler.py) uses a textured
fixture, malformed inputs and retries. [Manifest tests](../../Scripts/test-asset-manifest.py)
cover reuse in both directions and refusal of a partial batch.

For the two [metric fixtures](../../Scripts/generate-blender-architecture.py),
require the same packs across clean exports, source-derived material ranges
and at least 20% fewer triangles with a smaller sectioned binary. Compare
640×360 decoded offscreen images under the same cameras. Require normalized
RGB mean absolute error at most 0.002 and at most 0.5% of pixels differing by
more than eight code values in any RGB channel. Anticipate small differences
from raster interpolation. This covers eligible synthetic panels. Curved
surfaces, skinned geometry, cutouts, arbitrary decimation, screen-space
error selection and production performance need separate evidence.
