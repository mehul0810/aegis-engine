# ADR 0248 — Reserve one downstream queue slot before entering a connector

## Decision

For #83, [link two junctions](../development/intersection.md#two-junctions-with-a-single-storage-lane)
using their existing signals, permits and oriented exit checks. Keep one
downstream slot dedicated to the upstream lane. Stage both advances before
publishing either. Derive reservation ownership from existing permits and
the receiving queue instead of maintaining a separate occupancy table.

## Consequences

Testing downstream space only at the moment of transfer could strand a
vehicle inside the first junction. The reservation costs one slot and a
conservative tick before reopening. Other movements can proceed while
the destination is blocked. The author must ensure a whole vehicle fits
between conflicts. Arbitrary traffic networks and persistence of a linked
pair require separate integration evidence.
