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
ID, tick, entity and value in delivery order. Readers check record bounds
before decoding and reject trailing data. Maximum V2 payload size is 41,008 bytes.
The synthetic V1 migration fixture (`AEGWLD01`) contains only the common
header and deltas. Its first subsequent save emits V2.

Run `swift test --filter WorldStatePageTests`. The fixture changes a door,
moves an item and compares dormant catch-up to continuous updates, including
a same-tick checkpoint and store reopen. It injects a pre-publication error
and truncates a disposable generation. The [district crossing](living-world.md)
also restarts in a fresh process. Physical disk exhaustion,
full-scale traversal, save latency and independent game
qualification remain open under [#88](https://github.com/mehul0810/aegis-engine/issues/88).

Use `advanceEntities(to:maximumEvents:apply:)` when a dormant actor moves
between cells inside one region. Return the new cell and scalar together.
Reject invalid destinations by throwing from the pure reducer. Later events
in the same batch see staged moves. This uses the existing page format and
does not transfer ownership between regions.

## Durable observations

Use `NPCDecision.knowledge(in:)` after a successful tick and
`page.setKnowledge(_:for:)` on the registered observer at that tick. The
game assigns the space ID. Change it if the meaning of the local coordinates
changes. Replace or clear knowledge before reusing an entity identity.
Only the last observed sense, location, time and strength survive. The game
owns relationships, task state, whether a target remains valid and the
utility of uncertain information.

```swift
guard let saved = page.knowledge[observerID],
      var actor = NPCDecision(resuming: saved, in: spaceID, through: page.tick,
                              sightRadius: 6, cosHalfFOV: 0)
else { throw GameError.incompatibleState }
```

Finish dormant event batches first. Resume through the last completed tick,
then advance on a later tick. The original retention policy ages observations
over the entire gap. Use the new grid and budget for replanning. A new
search may defer movement even if a previously loaded path was available.
Apply the game's explicit migration policy when older pages have no observations.

Pages with knowledge and no activity records use V3 (`AEGWLD03`). The header adds one observer count
after pending count. Following deltas and events, each observer stores entity,
space, decision tick, capacity, lifetime in ticks and observation count.
Each observation stores ID, signed x and y, sense (0 sight or 1 hearing),
observation tick and IEEE 754 binary64 strength bits. Both collections use
strictly increasing ID order. A maximum of 14 observers with 32 observations
each brings the largest page to 63,192 bytes. Without either section the writer emits V2.
Earlier readers cannot open V3. See [ADR 0226](../adr/0226-dormant-observations.md).

## Interrupted activities and directed relationships

Use one stable identity for each actor and target throughout the lifetime
of a page. Register the actor with `set` first. Targets can be outside the
region. Resolve the target again before applying consequences. Neither
a relationship nor an active goal is a new observation.

```swift
let accepted = try page.beginActivity(for: actor, id: serial, goal: goalID, target: contact)
let travelling = try page.advanceActivity(accepted)
try page.save(to: store)
```

After reopening, read `page.actorStates[actor]?.activity`. Interpret its
step with the same game schema and replan from current observations.
Pass the exact token to `advanceActivity` or `finishActivity`. Finishing
with a signed relationship value replaces the directed value to that
target. Omitting it ends the task without changing relationships. Stage
changes on a copy when an event must commit with completion. Discard the
copy on failure. Publish to storage before external effects. Delivery to
other stores or processes has no exactly-once guarantee.

IDs are positive and strictly increasing per actor. Goal zero is reserved.
Tokens include region, actor, ID, goal, target and step. After rollback,
discard callbacks from the abandoned timeline. The page cannot distinguish
two copies of the same token. Keep one serialized owner per region.

V4 (`AEGWLD04`) adds an actor count after the observer count, which may now
be zero. After the V3 sections, write 1–14 actors in ascending ID order.
Each record contains actor ID, last activity ID, goal, target, step and
relationship count. An inactive record keeps its last ID with zero goal,
target and step. Append up to seven pairs of target ID and signed value in
strictly increasing target order. Capacity refusal preserves the active
task. Use `forgetRelationship` only for game-approved eviction. Completed
actors retain their slots to reject replay. Partition additional identities
into separate pages. Maximum payload is 65,440 bytes. Readers predating V4
cannot consume this opt-in format. See [ADR 0228](../adr/0228-actor-progress.md).

### Opt-in transfer-protected activities

`beginTransferProtectedActivity(for:id:goal:target:)` starts a new activity
with a transfer generation. Each successful regional transfer increments it,
so a retained pre-transfer token cannot match after a round trip. Game-owned
activity ID and progress are unchanged. A generation at `UInt64.max` rejects
the transfer without changing the group. This is opt-in: existing V4 activities
remain unprotected after load. End or cancel one and start a newly numbered
protected activity to adopt it. `beginActivity` keeps its legacy behavior.

The opt-in permanently changes the containing page to V5 (`AEGWLD05`), even
after its protected activities finish or leave. Older readers cannot read that
page or its group, and an older fallback generation may still contain V5.
Do not opt in until all readers of the save support V5. Rollback or restart can
restore an older matching token: the game must still invalidate in-flight
callbacks across those boundaries. The store is not an authentication or
external exactly-once delivery mechanism.

V5 stores region, tick and last event ID as big-endian UInt64, followed by
four big-endian UInt16 counts for entities, events, observers and actors.
The entity, event and observer sections match V4. Each actor has six UInt64
words: actor ID, last activity ID, goal, target, step and transfer generation;
a following byte holds relationship count in its low three bits and protection
in bit 7. Bits 3–6 are zero. An inactive or legacy activity has generation zero
and protection clear. Relationship pairs follow as in V4. A V5 page with
1–14 actors is at least 10 bytes smaller than its V4 equivalent; group saves
still enforce their aggregate payload limit. Readers reject malformed records.
See [ADR 0259](../adr/0259-transfer-protected-activities.md).

The diagnostic living-world route exercises a protected round trip on a
disposable branch and checks that the old token is rejected:

```sh
.build/release/aegis-demo --living-world-check --record-protected-transfer NEW_DIR
.build/release/aegis-demo --living-world-check --restore-protected-transfer NEW_DIR
```

The second command starts a new process. This is a bounded diagnostic route,
not an independent game or a physical presentation claim.

## Regional transfers

Choose [WorldStateGroup](../../Sources/Assets/WorldStateGroup.swift) when
several regions need one durable owner for a moving entity. Register 2–16
distinct region pages with group-wide unique entity IDs. Use a new private
directory for the whole group. Never keep publishing its members through
standalone stores. Quiesce the previous owner during migration, verify the
new save before switching and keep the prior save for rollback.

```swift
let initial = try WorldStateGroup([west, east])
try initial.save(to: store, replacing: nil)  // only on first publication
guard let current = try WorldStateGroup.load(from: store) else {
    throw GameError.incompatibleState
}
var next = current
let newIDs = try next.transfer(entity: actor, from: west.region, to: east.region,
                               cell: arrivalCell, observationSpace: commonSpace)
try next.save(to: store, replacing: current)
```

On load verify expected region IDs and game semantics before use. The game
owns stable IDs, cell validity and event meanings. To run dormant updates,
copy affected pages, advance them and construct a new group containing all
regions. Use a single serialized owner. A save compares the last published
payload with the expected prior snapshot and rejects changed membership,
decreasing page ticks or decreasing event ID counters. This check cannot
coordinate concurrent writers or distinguish byte-identical histories.
Do not reenter the store from cancellation hooks.

Transfer requires distinct regions at the same completed tick. Existing
knowledge retains its timestamp and must use the declared shared space.
Transfer only portable events. Destination events at the same tick run
first, then transferred events in prior delivery order with new IDs. The
old page's ID counter never decreases. Update references with the returned
mapping. Cancel callbacks from the old owner on every crossing, including
round trips where a token could become identical again. Refresh task tokens
from the destination. Publish staged state and ID changes only after the
whole save succeeds. On failure keep the previous group and retry from it.

Group V1 begins with `AEGGRP01`, then a big-endian UInt64 count. Each
entry in ascending region order has a UInt64 region ID, UInt64 byte length
and the canonical V2–V5 page. Migrate standalone V1 through the page
reader before constructing a group. The 65,536-byte payload cap includes 16
header bytes and 16 bytes per member plus its page. Checkpoint framing
adds 40 bytes per generation. Capacity refusal preserves the previous
publication. Checksum failure can recover an entire earlier generation.
An intact but invalid schema fails closed. See [ADR 0229](../adr/0229-region-group-publication.md).

## Scheduled regional saves

Use one `WorldStateGroup.Writer` for a private group directory in place of
direct saves. Create the store and scheduler before play. Keep the writer
on one serialized owner and retain both it and the scheduler until retirement.

```swift
let writer = try WorldStateGroup.Writer(store: store, jobs: jobs,
    estimatedMemoryBytes: WorldStateGroup.Writer.minimumReservation)
let ticket = try writer.submit(next, replacing: current)
// Continue private simulation on a separate value. At a safe boundary:
try await ticket.value()
```

Use `replacing: nil` only for the first save. For an attached simulation
pass a pure sendable `validatingSimulation:` closure as described below.
The proposal and comparison base are captured by value. Encoding, stale
checks, validation and publication use the synchronous group implementation
on a worker. The same 65,536-byte limit applies. Capacity or stale errors
can arrive on the ticket. Do not acknowledge the transfer until success.
If storage changed, reload and reconcile before submitting another proposal.

The 16 MiB minimum job estimate accounts for retaining two bounded groups
of up to 16 pages each, including candidates that fail encoding, and
temporary validation data. Increase the estimate for validator captures
and additional game work. This is a reservation, not measured RSS.
NPC observations detach oversized backing buffers at capture.
Overlap, cancellation and shutdown follow the [single-writer rules](sector-checkpoint.md#autosave).

## Saving simulation state with regions

Use group V2 when the game needs a simulation record at the same completed
tick as its regional pages. This is opt-in. Capture immutable values on the
simulation owner, then serialize and publish on the storage owner. Keep the
old live state until all validation succeeds. Never mutate the live session
or reenter storage in a validator.

For the street lab, assign a nonzero content ID to the exact layout,
objective and movement rules. Supply the authoritative completed tick.
Given two pages, a running simulation, its layout, and a private store,
the following pattern validates a candidate before replacing live state.

```swift
let record = try simulation.checkpoint(contentID: contentID, tick: west.tick)
let group = try WorldStateGroup([west, east], simulation: record)
func validate(_ bytes: Data, _ group: WorldStateGroup) throws {
    guard let page = group.pages[west.region], group.pages[east.region] != nil,
          group.pages.count == 2 else { throw WorldStateGroup.Failure.invalid }
    var probe = StreetSimulation(layout: layout)
    try probe.restoreCheckpoint(bytes, contentID: contentID, tick: page.tick)
    // Also check game-owned assignments and objectives against probe.snapshot.
}
try group.save(to: store, replacing: previous, validatingSimulation: validate)
```

On restart call `WorldStateGroup.loadSimulation(from:validatingSimulation:)`
with the same validation rules and expected region IDs. For a non-nil group,
restore its `simulation` into a fresh candidate with the expected content ID
and loaded page tick. Publish that candidate and the pages together.
A thrown restore leaves the receiver unchanged. An empty store returns nil.
On failure keep the previous live state. Do not silently generate a new game.

The V2 envelope uses `AEGGRP02` and the same count and length-delimited pages
as V1. The remaining bytes are one nonempty, game-versioned simulation record.
The entire payload still fits 65,536 bytes. All pages must share a tick
and have no due events. A validator must check the complete record including
its version, size, identities, cross-page consistency and semantic limits.
The store detects checksum damage. It cannot authenticate a save or prove
that a particular sequence of inputs produced it.

The legacy loader refuses attached records. The simulation loader refuses
page-only data. To migrate, load a known V1, reconstruct and verify the
missing state under the game's rules, then supply that V1 as `replacing`.
An interrupted migration or damage to the first V2 generation can leave
only V1. Repeat the explicit migration in that case. There is no automatic
downgrade or loss of an attachment. After two successful V2 writes,
checksum fallback recovers the older pages and simulation together.

### Street lab record

`AEGSTR01` occupies 88 bytes. After the eight-byte magic come six big-endian
UInt64 words for content ID, tick, step interval bits, elapsed clamp bits,
step limit and clock remainder bits. Seven big-endian Float bit patterns
store player X/Z/heading, car X/Z/heading and signed speed. Four bytes
(0 or 1) encode driving, goal reached, interaction held and pending press.
Matching clock settings and a running runtime are required. No CPU jobs,
GPU resources or wall-clock time are restored.

Both poses must fit the corresponding local walkable surfaces and headings
must lie within ±π. Walking requires zero vehicle speed. The lab admits
−5 to 20 m/s with a tolerance of one local coordinate ULP per step clamped
to 0.1–1 m/s for projected Float motion. Use a local origin with adequate
precision. This bound applies only to the street sample. The game owns
tick accounting and content identity. Use a different record format for
other simulations. See [ADR 0230](../adr/0230-simulation-continuation.md).
