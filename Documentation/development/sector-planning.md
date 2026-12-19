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

Use `swift test --filter 'WalkabilityTileTests|SectorPredictionTests'`
to exercise reversal, remote origins, re-entry, unload and replacement.
Runtime navigation mesh generation and long-distance route planning outside
the resident window remain open under #82.
