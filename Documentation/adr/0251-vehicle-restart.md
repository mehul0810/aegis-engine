# ADR 0251 — Restore free vehicle motion before admitting a new chassis

## Decision

For #83 and #76, pair a [bounded vehicle record](../development/interaction-lab.md#vehicle-record-v1)
with the existing junction checkpoint. Read transform and velocities under
one physics-world lock. Restore into new Swift values, validate the route,
then admit a dynamic box with initial velocities set before insertion.
Native admission and Swift decoding share one motion validator.

## Consequences

A pose alone loses momentum and hub phase. Applying an impulse after
creation would expose a partially restored body. A full solver snapshot
would couple this path to transient native state. The chosen scope
preserves a free chassis and its four raycast wheels. The game must
provide matching authored geometry and an appropriate local world
without conflicting contacts. The enclosing store owns integrity.
