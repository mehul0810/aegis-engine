# ADR 0240 — Share wall-derived connectivity across local and sector routes

## Decision

For #82, retain the four-neighbour tile for continuous level floors.
Sampling just the centres can miss a thin wall. Marking both centres
unusable would discard valid paths running alongside that wall.
Instead, expand the authored rectangles by the square footprint and
intersect both centres and cardinal segments. Store two edge flags per
cell in one byte, indexed at the lower endpoint for either direction.
Legacy flag grids need no edge array.

Both connected components and resumable search consult the same edge
predicate. One-shot queries use that search too. Sector navigation can
share the NPC grid's tile and components without recomputing them.

## Consequences

Construction is bounded by cells times obstacles. Use local coordinates
and rebuild when connectivity changes. The application still owns floor
coverage, portal placement, cross-seam collision and versioning. An
arbitrary triangle mesh or a multi-level building needs separate evidence.
See the [limits and example](../development/sector-planning.md).
