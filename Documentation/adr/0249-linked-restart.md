# ADR 0249 — Restore both ends of a reserved lane together

## Decision

For #83, embed two existing junction records in a [single link record](../development/intersection.md#restart-with-a-reserved-connector).
Bind their order, connector movements and world identity. Check both
against game-owned membership and reconcile the shared reservation before
publishing either. Derive ownership from the same permits and queue entries
that drive live admission.

## Consequences

Independent saves could duplicate or lose a vehicle across a transfer.
The enclosing world must commit the linked record with the matching
physical and route state. Restoring replaces transient permit owners but
preserves admission times and wait order. Single-junction files remain
unchanged. No separate reservation flag or second storage path is needed.
