# ADR 0246 — Reconcile crossing ownership before resuming movement

## Decision

For #83, keep queue age and occupied permits in the existing
[intersection controller](../development/intersection.md#restart-with-occupied-zones).
A fresh controller checks the bounded record against its authored movements
and independently supplied occupied and waiting identities before replacing
any state. Rebuild permits under a fresh owner. Preserve the original
admission ticks and wait order.

## Consequences

Replaying arrivals alone would change priority and could admit a conflicting
movement during a restart. Reusing old permits would let delayed clearance
callbacks release the wrong generation. The caller must discard those
callbacks, bind the replacement permits to the restored bodies, and save
the record with the rest of the simulation. The controller cannot infer
geometric clearance or authenticate the caller's roster.
