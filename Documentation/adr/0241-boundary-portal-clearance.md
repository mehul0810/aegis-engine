# ADR 0241 — Check both sides of a walking seam

## Decision

For #82, extend the existing wall sweep by one step on each perimeter.
Use the same edge byte as local movement, including two bits for negative
perimeter steps. Keep the geometry layout with the NPC grid so the caller
cannot supply a different footprint when binding checked portals.

Use the same reciprocal check in summary planning, loaded discovery and
explicit routes. One open endpoint cannot authorize the other. Compare
both the rounded world point and its addition residual so a large origin
does not erase a small local mismatch. Store the crossing data in summaries
without retaining obstacles or resident assets.

## Consequences

Checked links require aligned level floors and matched spacing and
clearance. Existing authored portals continue to support nonadjacent
connections under caller control. They cannot override a checked endpoint.
See the [navigation contract](../development/sector-planning.md).
