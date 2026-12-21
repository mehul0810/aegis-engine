# ADR 0247 — Release a crossing after the trailing corner clears

## Decision

For #83, add optional [exit checks](../development/intersection.md#whole-body-clearance-at-an-exit)
to the existing permit controller. Project both oriented half axes onto
the outward normal. Require strictly positive separation after the margin
and rounding allowance. Validate all sampled permits before applying the
existing queue transition once.

## Consequences

A sector change cannot establish that a long or turning body has left.
One local plane suffices for the district's straight exits. It avoids
coupling admission to a physics backend. Games remain responsible for
fresh pose data, conservative dimensions and exit placement. Keep the
manual clearance path for other shapes. Persist poses and geometry in
the owning world and rebuild samples with restored permits. The junction
record and queue policy stay unchanged.
