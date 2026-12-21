# ADR 0239 — Confirm movement against the resident sector window

## Decision

For #82, keep one leg of a planned corridor in a per-actor traversal.
Flattening the itinerary into future positions let a walker follow an
evicted destination. Repeating the tile search every tick would charge
waiting actors for work already performed.

Retain at most one tile path and one arrival cell in addition to the
bounded corridor. Check the current and next generation against both the
resident request and loaded manifest on each offer. The caller confirms
arrival after movement admission. A refusal or throw may retain the search
result but leaves the confirmed sector index and cell unchanged.

## Consequences

Applications must never reuse a generation for different navigation data.
They still own collision, dynamic blockers, transaction boundaries and
replanning. The cursor is transient. The district check tests eviction
between local movement and crossing without persisting a live path.
