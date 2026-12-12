# ADR 0155: Build bounded heightfield tiles from a shared sample grid

## Context

The existing [heightfield normal](../../Sources/Core/HeightfieldNormal.swift) helper
computes a vertex normal, but a caller must still triangulate terrain and keep its
render and surface queries consistent. The game owns world coordinates, terrain
data, tile selection, seam policy and collision or navigation integration.

## Decision

A [HeightfieldTile](../../Sources/Core/HeightfieldTile.swift) accepts a game-selected
world origin, positive X and Z sample spacing, cell counts and a bounded row-major
height grid with one extra sample outside each edge. Heights are local to the
origin's Y coordinate. Neighboring tiles use the same world grid, spacing, shared
edge heights and halo samples. The caller must arrange this agreement. The engine
does not infer or repair it.

The tile checks counts before allocating, limits the result to SceneMesh's vertex,
index and mesh-local coordinate bounds, and rejects non-finite input and degenerate
triangles. This is a limit on one resource and its local representation, not on the
game's world extent. The mesh uses an upward-facing fixed b-to-c diagonal. Vertex
normals use centered differences from the halo. Material color and optional
metallic-roughness factors are selected by the caller.

A local X/Z surface query chooses the same indexed triangle and evaluates its
piecewise plane. It returns local height and the geometric face normal. Rendering
uses smooth interpolated vertex normals, so its lighting normal can differ from the
face normal. Queries include exact outer edges and reject points outside the tile.
The caller chooses a consistent tile at boundaries and composes the tile origin
with the game's floating origin. No automatic physics body or navigation graph is
created.

## Validation and limits

[Unit tests](../../Tests/Unit/HeightfieldTileTests.swift) cover neighboring tiles,
halo normals, triangle winding, both cell planes, edges, invalid inputs and bounded
mesh sizes. These checks do not establish continuity when callers supply inconsistent
halos, terrain streaming, visual quality, physics integration or a qualified consumer.
