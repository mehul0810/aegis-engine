# ADR 0229: Publish related world regions together

Saving an actor into one directory and removing it from another exposes
two owners or no owner if publication stops between writes. A transfer
also changes the ownership of observations, task progress and future events.

## Decision

Offer an opt-in [world state group](../development/world-state.md#regional-transfers)
for game-selected regions sharing one checkpoint directory. Encode their
existing pages inside one bounded payload and publish through the current
two-generation checkpoint store. Validate the previous snapshot before
replacing it. Keep the single serialized writer and existing byte limit.

Stage on value copies at a completed tick. Preserve the stable entity ID
and rebind its active task. Reissue future events in destination order and
return the page-local ID mapping. Do not infer whether coordinates or event
semantics remain valid in a different region.

## Consequences

Participants must fit one payload. The group is a save boundary independent
of the loaded geometry window. Existing standalone saves remain usable.
Separate directories cannot participate in this transaction. Concurrent
writers, external side effects, arbitrary cross-group moves and guarantees
about power loss require separate work.
