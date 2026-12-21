# ADR 0242 — Route over supported treads using existing tile edges

## Decision

For #82, let one navigation grid describe a flight of level treads.
Check the common vertical opening of each adjacent pair as well as the
rise. Two cells can each fit a character while the step between them
leaves too little headroom. A symmetric rise limit lets the existing
connected regions, bounded search and sector summaries agree in both
directions.

Store at most one support interval per cell on the NPC grid. Pass only
the landing height and movement profile into checked portal metadata.
Keep the matched world height requirement at crossings. Represent a
change of level inside a tile and place the seam on the landing.

## Consequences

The caller supplies the support intervals and chooses limits appropriate
to its controller. The core never advances physics. The [room check](../development/room-route.md)
uses the same elevations for Jolt boxes and controller targets. See the
[navigation contract](../development/sector-planning.md#stairs-and-raised-landings)
for assumptions and limits.
