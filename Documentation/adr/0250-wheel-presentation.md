# ADR 0250 — Keep wheel phase with the contact controller

## Decision

For #83 and #76, retain suspension length, steer and bounded spin phase
with each [wheel](../../Sources/Physics/Swift/VehicleController.swift).
Advance phase with the post-step angular velocity even without contact.
Commit those values with the existing four-wheel impulse batch. Compose
a chassis-local transform only when requested.

## Consequences

The renderer can skip pose evaluation without changing collision,
traction or the phase seen at the next sample. Failed contact batches
cannot publish partially updated poses. No second simulation or render
dependency enters physics. The caller still owns the chassis transform,
interpolation and the game route. The [interaction check](../development/interaction-lab.md#vehicle-crossing-under-changing-detail)
compares full and reduced sampling through two junctions.
