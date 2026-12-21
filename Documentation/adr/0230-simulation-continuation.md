# ADR 0230: Save simulation continuation with its regional owners

The regional drive can reconstruct a crossing by replaying a known input
prefix. That cost grows with trip length and the inputs may be unavailable.
Saving a vehicle separately can pair it with the wrong generation of actor
ownership or pending events after recovery.

## Decision

Extend the [regional group](../development/world-state.md#saving-simulation-state-with-regions)
with one optional versioned record supplied by the consumer. Require a
shared completed tick, a semantic validator, the same payload budget and
one publication through the existing store. Keep the page-only encoding
and loaders distinct. A consumer explicitly migrates the last page-only
generation when it can establish the missing state.

The street sample supplies a fixed-width value record. Include fractional
time and input edges because a scene snapshot alone can duplicate or miss
the next interaction. Stage restoration against an existing runtime with
matching clock parameters. Keep game layouts and their identities outside
the storage layer.

## Consequences

One group can restore its simulation and regions without replaying prior
inputs. The consumer still owns compatibility, group membership and the
meaning of its bytes. No cross-directory transactions, runtime handles,
authentication or multi-writer synchronization are introduced.
