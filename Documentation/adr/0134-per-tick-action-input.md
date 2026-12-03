# ADR 0134. Preserve action transitions within each simulation tick

## Status

Proposed for the standalone input portion of issue #34.

## Decision

A final held-key set cannot distinguish a tap from an idle tick when the press and release
both arrive between simulation updates. A game supplies its own action identifiers and calls
`ActionInput.advance` once per tick with the ordered transitions assigned to it. The snapshot
contains the final nonzero values and the ordered presses and releases. A catch-up tick with
an empty batch retains held values and generates no new edges.

Several controls can drive one action. The strongest absolute contribution wins, and binding
declaration order resolves ties. Releasing one source releases the action only when the last
nonzero source clears. Disconnect clears only that controller. Focus loss clears all sources,
and a replacement map starts neutral before the next event. A press received before focus loss
remains in its original tick. Restoring focus does not replay it.

## Costs and follow-up

The reducer accepts up to 128 bindings and 256 events per tick. Invalid batches leave the prior
state intact. A changed control can require a scan of its action's bindings. Interruptions can
clear multiple controls. The unit tests exercise these limits and state transitions with synthetic
input. Device latency and per-frame cost still need measurement in a consuming host.

A native adapter must order device and lifecycle callbacks, filter keyboard repeats, bound its
own queue, and decide what to do when input exceeds a tick's budget. Revisit the budgets and
dead-zone policy against a real device trace when integrating that adapter.
