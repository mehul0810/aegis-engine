# Predictive requests and loaded-sector navigation

`SectorPrediction.ordered` accepts up to 256 nearby, unique game-selected
sector manifests and a straight motion segment. Project velocity over the
game's chosen horizon or provide a destination. The planner intersects
the segment against each sector's local bounds, sorts hits by entry time
then sector ID and skips requests exceeding the remaining byte allowance.
A stationary segment selects only containing bounds. The result is an
optional priority list. Keep required sectors separate, validate current
generations and apply pressure and residency limits when submitting work.
A prediction does not reserve bytes, issue I/O or prove availability.

`SectorWalkability.discover` uses precomputed connected regions in a loaded
tile and reciprocal authored portals. It minimizes crossings with ties
ordered by destination ID and seam ID. The local route within each tile
uses the existing cell search. This does not minimize total path length.
A disconnected part of a sector can be reached by leaving and re-entering
through another portal.

The caller budgets up to 256 discovered regions, including the start.
Each region scans up to 64 seams. A route spans at most 65 segments.
The expansion allowance covers local grid searches and actual crossings.
An exhausted budget returns no partial path. A missing, mismatched or
ambiguous destination is unavailable. Recheck all returned generation IDs
before following a cached path. Publish changed blockers with a new
generation. Portals are game-authored and can join nonadjacent volumes.

## Building local connectivity from walls

On a continuous level floor, construct `NPCNavigationGrid` with an XZ origin
at cell (0, 0), positive spacing and the actor's nonnegative half-width.
Use the same local units for all inputs. Cell centres use Float arithmetic
(`origin + Float(index) * spacing` on each axis). Nonfinite or collapsed
centres reject the grid. The caller supplies floor coverage, solid vertical
walls and any additional blocked cells.

```swift
let grid = NPCNavigationGrid(revision: 1, width: 5, height: 6,
    origin: [-2, 0], spacing: 1, clearance: 0.3,
    obstacles: room.walls, blockers: [])
let navigation = grid.flatMap { SectorWalkability(grid: $0, portals: portals) }
```

The constructor checks at most 4,096 cells against up to 256 axis-aligned
rectangles and accepts up to 256 unique in-grid blockers. Build once per
revision outside the decision loop. A square footprint touching a wall
blocks a centre or a full cardinal step, even between two clear centres.
This is conservative for a disc. The sector shares the grid's connected
regions and blocked edges. Portals still need walkable perimeter cells.
Change both grid revision and sector generation when connectivity changes.
With the original `portals:` initializer the game verifies the crossing.

### Indexed level floors

For a level collision surface, pass its local vertices and complete
upward-facing triangles to `NavigationFloor`. The ceiling is a local Y
coordinate. The first grid centre is in the same XZ frame as the vertices.
Cook once per surface and reuse the result as reservations change.

```swift
let floor = NavigationFloor(vertices: vertices, indices: indices, ceiling: 3,
                            width: 5, height: 6, origin: [-2, 0], spacing: 1)
let map = floor.flatMap {
    NPCNavigationGrid(revision: 1, floor: $0, actorHeight: 1.7,
                      clearance: 0.3, obstacles: room.walls, blockers: [])
}
```

The input must be a consistently wound, conforming triangulation of a
single horizontal floor. A reversed, degenerate or duplicate directed
edge, invalid index, inconsistent elevation or nonfinite coordinate
rejects the cook. Shared edges must match exactly, including any splits
along a side. Coincident positions may use distinct indices. The cook
does not certify mesh topology or repair cracks and T-junctions.

A cell needs support throughout its interior. Cell sides bisect adjacent
centres and extend half a spacing beyond the outside centres. A floor
boundary through a cell blocks it, even if its centre is clear. A
boundary along an axis-aligned cell side is allowed. Ambiguous diagonal
contacts can conservatively close cells. A valid empty grid offers no
route. Keep one floor per sector, use checked portals at level landings
and publish a new generation for changed geometry. The actor must fit
the same width and headroom checks as on stairs.

The limits are 4,096 vertices, 12,288 indices, 4,096 cells and 1,048,576
cell–boundary-edge pairs after cancellation. Partition larger inputs
before cooking. The result holds per-cell support without the source mesh.

### Stairs and raised landings

For a stair flight, pass one row-major `NPCNavigationGrid.Tread?` per
cell to the geometry initializer. Each tread supplies local floor and
ceiling Y in metres. Use nil for a hole. A nonfinite or inverted interval
rejects the grid. A valid interval with too little room blocks that cell.
The existing 4,096-cell limit applies. Keep one support per XZ cell and
use separate sectors for overlapping storeys.

```swift
let flight = NPCNavigationGrid(revision: 2, width: 3, height: 1,
    origin: [0.5, 0.5], spacing: 1, clearance: 0.25, obstacles: [], blockers: [],
    treads: [0, 0.1875, 0.375].map { .init(floor: $0, ceiling: 3) },
    actorHeight: 1.7, maximumStep: 0.25)
let landing = flight?.footPosition(at: [2, 0])
```

Treads meet halfway between adjacent centres. The outside edge is half
the nominal spacing beyond its centre. The actor's full width must be
strictly smaller than the nominal and actual centre spacing. Include
controller margins in the clearance and actor height. Choose a symmetric
step limit within both the controller's ascent and descent capabilities.
The absolute rise must fit this limit. The lower ceiling minus the higher
floor must fit the actor, including during descent. Walls and blocked cells
still apply. Changing any of these inputs requires a new revision.

`footPosition(at:)` returns a local target only for an open cell with
explicit support. Confirm physical arrival before advancing the route.
Controllers still handle contacts, available traction and moving bodies.
This model assumes level treads with vertical risers. It does not test
sloped surfaces, overhead objects outside the supplied intervals or jumps.

### Ramps from indexed heightfields

Use the same regular `HeightfieldTile` for collision and navigation. This
initializer accepts square cells within the existing heightfield limits
of 2,048 cells and 4,096 vertices per tile. The tile's local
XZ origin is the mesh corner. Walls, ceiling Y and returned foot positions
are all relative to the tile origin.

```swift
let map = NPCNavigationGrid(revision: 2, heightfield: tile,
    maximumGrade: 0.25, actorHeight: 1.7, ceiling: 3,
    clearance: 0.3, obstacles: [], blockers: [])
let target = map?.footPosition(at: [1, 0])
```

Grade is rise divided by horizontal run. A value of 0.25 allows a 25%
grade. Choose a limit within the controller's slope capability and include
contact margins in the actor dimensions. Both geometric triangles must
meet the grade limit. Even the highest corner must leave the requested
height below the horizontal ceiling. The footprint must fit strictly
inside each cell at its centre. A steep face or low ceiling closes just
that cell. A missing grid signals invalid input or unsupported geometry,
including a fine-to-coarse transition strip. Foot targets use the indexed
surface at the centre. Confirm movement against physics as on stairs.

For checked crossings, provide a flat landing cell on each side. Both
grids must use heightfields with the same grade and actor profile. Use
each tile's origin as its sector origin. The landing heights must match
in world space. The sector face must coincide with the indexed edge as
well as the half-spacing position. Float rounding can make those differ,
in which case the link stays closed. This path does not join two slopes
across a seam.

### Checked crossings between adjacent floors at the same height

Use `SectorWalkability(grid:boundaryPortals:)` on both sides for one
cardinal step between geometry-derived grids. For example, a two-cell
strip starting at (0.5, 0.5) with one-metre spacing can bind its east
end with `[eastSeam: (cell: [1, 0], side: .highX)]`. The next strip
binds its west end with `[westSeam: (cell: [0, 0], side: .lowX)]`.
Both seams name the other sector and use the same seam ID.

The grid origin is relative to the sector origin. The floor is the local
minimum Y unless an explicit tread or heightfield supplies the landing
height. Both landing grids must then specify matching actor heights and
the same type and value of movement limit.
Each manifest must have sufficient vertical room above the landing.
Keep rises inside the tile and cross on a level landing.
The centre must be half a step inside the specified face and
the footprint must fit across its width. The centre must lie strictly
inside the face along its width even with zero clearance. Both sides must
agree on spacing, clearance and the exact sum of origin and local face point.
Supply all solid rectangles intersecting the swept footprint across the
step, including any from outside these two sectors. Each side sweeps a
full step against its own rectangles. A wall on either side removes that
crossing from search without closing other doors. The game still owns
floor coverage, moving-body admission and vertical clearance.

A flag grid, non-walkable endpoint or wrong tile edge rejects construction.
Manifest misalignment, blocked links and mixed checked/authored pairs are
excluded during planning. An explicitly requested invalid crossing returns
`.invalidCorridor` from `route`. Use authored portals for nonadjacent links.

The [room route](room-route.md) uses these walls for both navigation and
Jolt collision. General triangle soup and multiple storeys within a
single tile are outside this contract.

Use `swift test --filter 'NavigationFloorTests|RampNavigationTests|StairNavigationTests|BoundaryPortalTests|NPCDecisionTests|WalkabilityTileTests|SectorPredictionTests'`
to exercise reversal, remote origins, re-entry, unload and replacement.

## Routes through unloaded sectors

For a journey extending beyond the active window, extract a
`SectorWalkability.Summary` from each validated generation during cooking
or loading. Supply up to 64 distinct walkable endpoint cells per summary.
Only an origin or destination needs its endpoint listed. Intermediate
sectors need their reciprocal portal connectivity. The summary retains
a sector ID, generation ID and connected-component numbers for up to 64
portals and 64 endpoints. Checked links also store their face, world point,
rounding residual, spacing and clearance. No tile or wall list is retained.

Pass up to 256 unique summaries to `SectorWalkability.plan`. Select a
bounded district for each request. The shared search uses the same region
budget, crossing limit and deterministic ties as `discover`. A successful
corridor minimizes crossings within the supplied graph. It can omit a
shortcut outside that graph. Duplicate IDs, unregistered endpoints and
wrong endpoint generations yield `.unavailable`. An unresolved neighbor
on an exhausted search also gives `.unavailable`. A complete disconnected
search gives `.unreachable`. Budget exhaustion returns no partial itinerary.

A corridor alone grants no movement. Use its sector IDs and generations
to request the current and next tiles. Start at index zero and pass the
actor's actual sector and cell to `corridor.leg`. The entry must match the
start or the previous crossing's arrival cell. The existing bounded local
search checks the live generations and both sides of each seam. One leg
finishes at the arrival cell of the next sector. The last leg stays within
the destination and finishes at the goal. Consecutive legs include their
shared endpoint. Charge the returned expansions to the caller's budget.
Advance the index only after reaching the end of the leg.

Keep the window stable while using a raw leg. For cell-by-cell movement,
create one `SectorWalkability.Corridor.Traversal` per actor. Call
`advance(in:from:cell:maximumExpansions:confirming:)` with the observed
sector and cell. Keep the window stable for that call. It checks both
resident generations before offering even a cached step. Return true only
when the actor reaches that cell. False waits at the same waypoint. Throwing
preserves confirmed progress but cannot roll back external changes. Budget
the full grant on a throw or failed search. Charge the returned cost on
`.waiting` and `.moved`. A cached step costs zero search expansions.
After the last move, `isAtGoal` becomes true and another valid call returns
`.arrived` without invoking the callback.

Stop on unload, retain the
actual actor state and retry after admission. Refresh summaries and replan
on generation change, deviation or a changed blocker. Never reuse a
generation ID for different cells or seams. Simulation and collision
remain authoritative. The [district crossing](living-world.md) exercises
a rejected load and retry. Geometry-derived navigation meshes, durable
itineraries, shared scheduling across districts and independent gameplay
qualification remain open under #82.
