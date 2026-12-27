# ADR 0285: Resume one streamed actor from an atomic route checkpoint

## Decision

For [#146](https://github.com/mehul0810/aegis-engine/issues/146),
extend the [existing native sample](../development/snapshot-route.md#entity-and-sector-continuation)
with an opt-in second format. Keep the sample's entity identity, appearance,
speed, visits, crossing count, generation and objective in one payload
at an accepted tick. Use [CheckpointStore](../../Sources/Assets/CheckpointStore.swift)
and its existing writer. A new session binds the saved stable ID to a
new ECS handle. It rebuilds the required sector through the existing
resident asset, collision and navigation owners.

## Why

The original inspection frames establish reconstruction of a player pose.
They cannot establish that the next component update runs exactly once
on the correct entity. Compare both frames and state on either side of
a fresh process boundary, including after the return crossing.
This small, single-owner route fits the existing two-generation contract.
A multi-region transaction continues to use [WorldStateGroup](../development/world-state.md).

## Consequences

Legacy readers cannot accidentally consume the new envelope. Migrate
only the two known outbound bookmarks, with their exact previous
generation as the publication precondition. Ignore an interrupted
staging file. Reject unknown and inconsistent records even when the
checksum matches. A checksum detects storage damage and supplies no
authenticity guarantee. Restrict this route to a private disposable
directory with one serialized writer.

Keep the storage mechanism independent of the game's progression rules.
No general-purpose entity serialization, physical presentation, durability
across power failure or independent consumer qualification follows from
the [offscreen checks](../../Scripts/test-snapshot-restart.py).
