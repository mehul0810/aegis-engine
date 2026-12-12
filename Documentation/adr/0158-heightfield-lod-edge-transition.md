# ADR 0158: Join one heightfield edge to a coarser neighbor

## Context

[Heightfield tiles](0155-heightfield-tiles.md) have bounded per-tile geometry.
A finer tile beside a coarser tile can show a crack when its intermediate edge
heights differ from the coarse edge. The game owns LOD selection, world origins,
streaming and which tiles are adjacent.

## Decision

An existing fine tile can request a new tile with one
[transitioning edge](../../Sources/Core/HeightfieldTile.swift). The operation accepts
one unmodified coarse neighbor and returns nil unless both spacing axes are in a
2:1 ratio, the full selected edges coincide in representable world coordinates,
the vertical origins agree, and every shared coarse vertex has exactly the same
height. The fine edge must contain an even number of cells. No chip, map-area or
world-coordinate maximum is introduced. A world coordinate whose individual edge
steps cannot be represented is rejected for this operation.

The transition replaces each pair of edge cells with three upward-facing triangles.
Only coarse-aligned boundary endpoints are indexed. Their heights and smooth shading
normals match the coarse mesh. Intermediate boundary vertices remain in the bounded
vertex array but are unindexed. Their heights and normals represent the midpoint for
inspection, while the rendered edge interpolates directly between its endpoints.
The source tiles remain unchanged.

Surface queries on the transition strip evaluate those emitted triangles. Queries
outside it use the original cell planes. This keeps collision or navigation consumers
aligned with the mesh while leaving integration and a boundary tile choice with the
game. Returned surface normals are geometric face normals. Non-coplanar neighbors
can have different face normals across the join even when their smooth rendered
normals and boundary heights agree. Consumers must use a nearby view origin and
manage Float precision when transforming both meshes for rendering.

Only one edge may be transitioned. Already transitioned neighbors and mixed-corner
transitions are rejected. A caller must create and publish mesh and query data from
the same returned tile. The operation does not schedule streaming or choose LODs.

## Validation and limits

[Tests](../../Tests/Unit/HeightfieldTileLODTests.swift) cover all four edge directions,
large representable origins, malformed or shifted neighbors, index winding,
intermediate and endpoint heights, shading normals, and local surface queries
against the emitted triangles. This is synthetic geometry evidence. Native rendering,
consumer adoption, multi-edge joins and independently qualified level-of-detail
transitions remain separate checks.
