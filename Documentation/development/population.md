# Population admission and recurring actions

`PopulationRoster` owns membership in one active window for [#83](https://github.com/mehul0810/aegis-engine/issues/83).
The game supplies stable IDs, target cells and changes. The roster caps active
membership at 4,096, applies a caller-selected density ceiling to each cell
and accepts at most 256 changes per tick. Lower limits are supported. A move
counts once. A full cell may exchange occupants in one atomic batch.

Use a serial owner. Apply at most one accepted batch per tick. Every ID
appears at most once across all three change lists. Only existing members may
move to a different cell or leave. Only absent IDs may enter. A rejected batch
consumes no tick. Retry with a smaller batch or different destinations. The
sorted `members` snapshot is for inspection. Use `count(in:)` and `cell(of:)`
for individual queries. Empty cells retain no entries.

The game still owns durable state, spawn selection, simulation handles,
relevance and collision checks. Stage a roster value alongside any related
changes and publish it only on success. Preserve handles on moves. Release
intersection reservations only after physical clearance.

For [#82](https://github.com/mehul0810/aegis-engine/issues/82), `PopulationRoutine`
samples up to 64 strictly increasing phase starts beginning at zero in a
positive tick period. Action IDs have game-defined meanings. Pass up to
16 absolute intervals for temporary overrides such as shelter or danger.
End ticks are exclusive. Higher priority wins and lower action ID resolves
ties. After expiry, sampling uses the current phase even after a long absence.
This chooses a desired action only. The caller checks reachability and owns
transition effects, memory and execution.

Run `swift test --filter PopulationTests`. The fixtures require identical
membership after reversed cell swaps, no partial changes on rejection, and
exact action IDs across interruptions, phase boundaries and a large tick gap.
Dense gameplay, navigation, full crowd behavior and hardware performance
remain separate gates.

## Active decisions and dormant observations

Use `WorldStatePage.exchangeDecisions(at:in:actors:suspending:resuming:)`
between two successful decision ticks. Finish the page's due event batches
first. Supply the completed tick, the game's observation space ID, and the
same compact actor dictionary used by `NPCDecisionBatch`. Suspend only
actors that sensed through that tick. Resume only absent IDs with saved
knowledge in that space and game-selected sensing settings. When the
coordinate system changes, explicitly migrate or discard old observations.

The operation stages one page and its active group. A rejected identity,
space, time, capacity or sensing setting leaves both unchanged. The group
admits at most 64 active minds. Each page retains up to 14 observers,
including snapshots of active minds. Resuming does not free a page slot.
Refresh active knowledge at a save boundary. Clear obsolete snapshots
only when the game intentionally discards that actor's memory. Across
multiple pages, stage the entire set before publishing any changes.

Resumption ages observations and starts fresh navigation on the next tick.
Use [active search restart](living-world.md#active-search-restart) for a
pause at the same tick. Sensing membership is separate from physical
membership. Keep critical collision, occupancy and movement under their
existing owners. The game still selects relevance and validates targets.

### Protected activity callbacks at decision boundaries

[#200](https://github.com/mehul0810/aegis-engine/issues/200) extends the existing
opt-in V5 activity generation to actual sensing suspension and resumption.
Either transition invalidates outstanding callbacks for that actor without
changing its activity ID, step, target or relationship history. The
generation increment and current observation snapshot publish in the same
staged exchange as the active decision dictionary; an exhausted generation
or any invalid member rolls the entire exchange back. Legacy activities
retain their previous token behavior. On resumption the page now stores the
same aged, pruned observation snapshot as the restored mind. World events
that happened while dormant do not become observations by being applied to
the page.

Capture decision-dependent asynchronous work using
`ActivityTimeline.captureActive(for:in:observationSpace:decisions:)` with the serial owner's
current compact active set at the completed page tick and observation space.
A same-tick retained snapshot must also match exactly. This is a value check,
not proof of map ownership: always supply the serial owner’s current set,
never a retained copy. A dormant actor cannot admit new decision work
through this API. An existing callback fails after either membership
transition, including a same-region round trip without activity progress.
Install a fresh timeline on successful restore/rollback as before. Raw
activity operations and game-managed capture remain available only when the
consumer owns their lifetime. The engine does not infer target presence
from memory, relationships or planner predictions; revalidate the game facts
and use `replan` when a target is stale.

When a confirmed activity produces future in-world consequences, call
`ActivityTimeline.finish(_:in:relationship:consequences:)`. Supply at most
64 events with valid, strictly increasing page event IDs and future ticks.
Progress, relationship and all events commit together or none do. Finishing
the same callback again is rejected. Publish the staged world page/group
through the existing checkpoint owner before admitting external effects.
Neither a V5 generation nor a game event queue authenticates saved data or
guarantees exactly-once delivery outside this world record.

The added `DormantActivityLifecycleTests` source covers expired knowledge,
saved/resumed callback invalidation, transactional replan and consequence
commit, corrupt/overflow generation admission and rollback after a late
failure. It has not been executed under the owner's test waiver. Compare
uninterrupted, dormant and fresh-process independent-game traces at matched
ticks and frozen capacity/time budgets before any qualification. No physical
or independent-consumer evidence is claimed.
