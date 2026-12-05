# ADR 0141: Bound active entity queries by cell membership

## Status

Proposed for the standalone Core prototype in issue #12.

## Decision

The existing `EntityRegistry` owns three optional per-entity values: a validated
`SceneRenderPose` transform, a game-assigned `EntityCellID`, and an active or
dormant state. Registry capacity bounds the number of values and cell-index
entries. Cell identifiers are opaque game-selected keys and do not encode or cap
the game's world extent.

The registry indexes member slots in a set per cell. Cell membership changes and
destruction update the set. Destroying an entity clears all three values before
its slot can be reused. Stale or foreign handles cannot change component state.

An active-cell query examines only the slots indexed for the requested cell,
sorts those slot identifiers, and returns a point-in-time list in ascending slot
order for entities that have a transform and active state. The result reports
candidate count so callers and tests can distinguish cell work from total
registered count. A cell's candidate count and returned list are each bounded by
registry capacity. Sorting cost grows with the selected cell's member count.

## Consequences

This is a synchronous storage and query primitive. It does not update itself from
transforms, select cells, schedule fixed steps, define a world extent, stream
cells, or integrate with native host lifecycle. Games retain ownership of cell
selection and activation policy.
