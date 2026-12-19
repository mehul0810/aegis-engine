# Streamed world state pages

`AegisAssets.WorldStatePage` records changed scalar values for one game-defined
region. A stable entity ID identifies one value and a current cell. Moving
the entity with `set(entity:cell:value:)` replaces that entry. The consumer
owns cell membership, units, identities, initial state and the interpretation
of signed 64-bit values. The region is a storage partition and can span cells.

Use a private, dedicated directory per page and a single serialized owner.
Load with `WorldStatePage.load(from:region:)` before making changes. A new
directory returns nil. A mismatched region or invalid schema throws. Submit
`save(to:)` away from the frame loop and wait for success before unloading.
The existing [checkpoint store](../../Sources/Assets/CheckpointStore.swift)
publishes an entire page at once. Truncated generations can fall back to an
older valid checksum. An intact but incompatible schema fails closed.
The caller must prevent stale snapshots from overwriting newer state.

## Reactivation

1. Register each changed entity before scheduling events against it.
   Use positive, strictly increasing event IDs per page. The last issued
   ID survives consumption and reload. Never wrap or reuse it.
2. Enqueue events for future simulation ticks. Delivery follows due tick
   and then ID, independent of dictionary ordering.
3. Call `advance(to:maximumEvents:apply:)` once per granted batch. The
   consumer supplies a pure reducer receiving the event and previous value.
   A throw preserves the entire pre-batch page for retry. Each successful
   batch consumes its events and can be checkpointed, even within a tick.
4. Keep the page dormant until the method returns true. A partial batch
   can leave pending events at the current tick. Resume at the same target
   or later. Idle spans skip directly to the next due event. Continuous
   motion and real-time side effects require separate game policies.

Each page holds up to 1,024 deltas and 512 events. At most 64 events execute
per call. Ordered insertion and queue compaction can move up to 512 entries.
Callers budget page count and reducer cost separately. These bounds impose
no limit on world area. A page cannot atomically move data between two
independently committed directories.

## Storage and tests

All fields after the eight-byte magic are big-endian 64-bit words. Signed
values use two's complement. The common header stores region, tick and
delta count. V2 (`AEGWLD02`) adds the last issued ID and pending count.
Deltas store entity, cell and value in ascending entity order. Events store
ID, tick, entity and value in delivery order. Counts and exact byte lengths
are checked before parsing records. Maximum payload size is 41,008 bytes.
The synthetic V1 migration fixture (`AEGWLD01`) contains only the common
header and deltas. Its first subsequent save emits V2.

Run `swift test --filter WorldStatePageTests`. The fixture changes a door,
moves an item and compares dormant catch-up to continuous updates, including
a same-tick checkpoint and store reopen. It injects a pre-publication error
and truncates a disposable generation. Physical disk exhaustion, separate
process restarts, full-scale traversal, save latency and independent game
qualification remain open under [#88](https://github.com/mehul0810/aegis-engine/issues/88).

Use `advanceEntities(to:maximumEvents:apply:)` when a dormant actor moves
between cells inside one region. Return the new cell and scalar together.
Reject invalid destinations by throwing from the pure reducer. Later events
in the same batch see staged moves. This uses the existing page format and
does not transfer ownership between regions.
