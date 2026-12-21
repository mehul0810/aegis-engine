# ADR 0243 — Derive ramp connectivity from the indexed heightfield

## Decision

For #82, reuse the existing four-neighbour search, portal checks and
geometry-derived wall masks. Cook one support per regular heightfield
cell. The centre can lie on a diagonal whose other triangle is too steep.
Inspect both indexed faces and the maximum corner height before admitting
the centre returned by the existing surface query.

Apply the grade limit to geometric faces. Applying a stair rise allowance
to successive centres would change the allowed slope with cell spacing.
Only level landings can contribute checked portals. Match the tile origin
to the sector and keep grade and stair profiles distinct.

## Consequences

The grid retains centre heights and level flags without retaining the mesh.
Its existing cell limit bounds the cook. A coarse transition strip changes
the triangle layout and requires separate handling. The [room route](../development/room-route.md)
exercises a shared collision surface, with no rendering or production
qualification claim.
