# ADR 0244 — Cook cell support from a level collision mesh

## Decision

For #82, derive a reusable floor mask from the upward faces already
selected for collision. A ray through each centre can miss a crack or
enclosed hole. Summing triangle areas could hide a missing patch behind
overlapping faces.

Cancel oppositely directed shared edges by exact position. Reject any
cell whose interior intersects a remaining boundary. With no boundary
inside a cell, the winding number is constant throughout its interior.
Require one layer of support using a horizontal ray. Bound the number
of cell and boundary pairs before scanning. Reuse the existing tread
grid, wall sweeps, search and sector contracts. Require checked portals
to coincide with the computed outer edge as well as the half-cell
distance. Rounded subtraction alone can hide a gap near zero.

## Consequences

The caller supplies a conforming triangulation at a single elevation.
Conservative closure at an ambiguous contact may require a finer grid.
Dynamic occupants do not require rebuilding floor coverage. See the
[input limits](../development/sector-planning.md#indexed-level-floors)
and [room integration](../development/room-route.md).
