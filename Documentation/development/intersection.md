# Single-junction admission

`IntersectionControl` is an opt-in fixed-tick policy for [#83](https://github.com/mehul0810/aegis-engine/issues/83).
An author supplies up to 64 movements through one junction. Each lane or
crossing occupies a nonempty mask of conflict zones. Include the shared
approach, destination and crossing footprints where relevant. A missing
conflict in the author's masks cannot be inferred from geometry.

Use one serial owner per junction. Preserve that instance and each agent's
stable ID across cell and representation changes. Call `advance` with
increasing ticks, enabled movement IDs, blocked zones and new arrivals.
An agent enters only on a new permit. Check downstream space before enabling
entry. Continue collision checks and local avoidance while moving. Return the
permit in `cleared` only after the entire body has left. Cancel queued
agents by ID before despawn. Reuse IDs on a later tick. Do not fork a live
controller into independent owners.

Older eligible arrivals win. Within a tick, higher author priority wins,
then lower agent ID. An eligible blocked waiter protects all its zones from
newer contenders while prior permits drain. Red or physically obstructed
paths reserve nothing while waiting. The caller must eventually enable each
path and clear existing occupants. Overdue waiters are reported at the
configured tick threshold. A timeout cannot evict a body. Invalid batches
leave the previous state and tick intact for retry.

The combined capacity is 1–256 agents per junction, with at most 64
simultaneous permits. Work scans this bounded queue and sorts new arrivals.
The transient UUID distinguishes independent owners and is excluded from
deterministic replay. Run `swift test --filter IntersectionControlTests`.
The signal fixture requires 50 crossing requests and 25 lane requests to
drain within 76 ticks including one obstruction, with no duplicate agents or
simultaneous conflicting permits and identical traces in reverse input order.
This synthetic check does not validate vehicle trajectories, crowd density,
network connectivity, physical clearances or production performance.

## Whole-body clearance at an exit

For one-way travel past a straight boundary, author an `ExitPlane` per
movement beyond its last conflict. Point its normal out of the junction.
At each tick construct an `ExitSample` from the current permit and a
rectangle enclosing the entire body. Use one local frame and consistent
units for the plane, margin, center and half sizes. Pass the samples to
`advance(tick:green:checking:)`. The [district](living-world.md) checks
both directions. The center changing sectors alone never releases a permit.

The nearest corner must strictly clear the margin. Touching, ambiguous
rounding and omitted samples hold occupancy. Invalid dimensions, poses,
movement mismatches, stale permits and duplicate bodies reject the input.
Rebuild samples after movement, rebase or restore. The caller supplies
fresh poses, sufficient margin for input uncertainty and a valid exit for
each movement. A sample cannot detect reversal after release, swept
collisions, or an incorrect plane. Use explicit `cleared` permits for
other geometries after your own checks.

## Restart with occupied zones

At a committed tick, save `control.checkpoint(junctionID:tick:)` alongside
the same generation of body state, routes, signals and approach membership.
Change the game-owned junction ID when a change to geometry or policy
changes the meaning of a movement. The record includes the full authored
movement table, capacity and overdue threshold. Use an integrity-checked
container such as the existing [checkpoint store](sector-checkpoint.md).
The subrecord has no checksum or authentication of its own.

Create an unused controller with the same configuration. Independently
reconstruct the agents holding zones and the agents queued for entry.
Pass both sets as agent/movement pairs to
`restoreCheckpoint(_:junctionID:tick:occupied:waiting:)`. They must match
exactly. Include agents still holding approach permits even if their
centers have yet to enter a zone. Confirm actual occupancy using the
game's collision and movement state. Check the completed tick and the
game's saved routes before publishing the restored world.

Keep the returned permits for clearance. They replace the previous tokens.
Do not repeat arrival effects, grant a second permit or respawn a body.
On failure keep motion paused and recover the matching world generation.
The receiver remains unchanged. Never clear a permit merely to resolve a
mismatch. Queue ages and permit ticks survive, but overdue time does not
prove clearance. See [ADR 0246](../adr/0246-junction-restart.md).

### Record v1

All numbers are unsigned big-endian 64-bit words. The 64-byte header
starts with ASCII `AEGJCT01`, then junction ID, tick, capacity, wait limit,
movement count, active count and waiting count. Each remaining row is
24 bytes. Movement rows in ascending ID order contain ID, zone mask and
policy (priority in bits 0–7 and crossing in bit 8). Active rows contain
agent ID, movement ID and admission tick in permit order. Waiting rows
contain agent ID, movement ID and arrival tick in service order. The
maximum size is 7,744 bytes. No transient owner ID is persisted.

### Release probe

Build the [shared NPC probe](living-world.md#matched-search-probe) first.
Use new directories under its disposable work directory.

```sh
(
  for walkers in 30 50; do
    /usr/bin/time -l "$work/npc-search" --record-crossing "$walkers" "$work/junction-$walkers" &&
    /usr/bin/time -l "$work/npc-search" --restore-crossing "$walkers" "$work/junction-$walkers" || exit 1
  done
)
```

One shared zone is blocked on tick 1. Every third tick enables the lane.
The second car holds its permit from tick 6 through tick 9. Record at tick
7, then require both uninterrupted and restarted runs to match the expected
occupant, waiting order and overdue IDs at every subsequent tick. The
fixture derives its two rosters from the scripted schedule. With 30 walkers
and 15 vehicles the junction must empty at tick 50. With 50 walkers and
25 vehicles it must empty at tick 80. Require p95 below 10 ms for admission,
restore including storage within 50 ms, and peak RSS below 64 MiB. Timing
excludes comparison. This headless probe measures one logical junction.
It does not serialize physical trajectories or measure rendering.

## Two junctions with a single storage lane

Use `IntersectionControl.Link` when the space between two junctions can
hold one entire vehicle clear of both conflicts. Supply two distinct unused
controllers as templates and identify a departure lane at the first gate
and a receiving lane at the second. Each link creates independent permit
owners. Keep one serial owner of the resulting value. Never fork it.

Pass an `Input` for each gate on the same increasing tick. Use globally
distinct live agent IDs. Supply current exit samples at the gate that
issued each permit. The upstream admission reserves the connector. When
the rear clears the first gate, the controller submits the same ID to the
receiving queue exactly once. Hold the receiving signal red until the
vehicle can actually enter. A green signal may grant entry on the transfer
tick. Advance the body's route on the corresponding admissions. Use
`transferred` to move its queue ownership and `reservedBy` to inspect the
connector. Reopen the departure on the tick after downstream clearance.

The link masks only its departure while occupied. Other movements follow
the original conflict masks and signals. The downstream capacity includes
one dedicated slot even while empty. External arrivals cannot use that
slot or request the receiving lane. A queued transfer cannot be cancelled.
If either batch fails, both controllers stay at their previous tick.
Correct the input and retry. A stalled vehicle keeps its reservation.
Use overdue IDs to investigate and restore safe progress, never to revoke
a permit. Each tick scans the two bounded rosters. This API covers a
one-way pair without branching or cycles. It does not verify storage
geometry or resolve physical gridlock.

The [district check](living-world.md) runs two carts through a 2 m connector
with a conflicting pedestrian and a blocked receiving junction. Both
arrival orders must transfer IDs 1 and 2 exactly once and finish at tick 10.
The first vehicle still blocks departures at x = 6.3 m.

Run the release probe above with `/usr/bin/time -l "$work/npc-search" --linked-crossing`.
The first vehicle transfers on tick 2 and waits through tick 9. Its downstream
permit clears on tick 11. Every subsequent cart takes three ticks. Require
30 walkers and 15 vehicles to drain at tick 53 and 50 walkers and 25 vehicles
at tick 83 in both input orders. Check the active, waiting, overdue and
finished identities every tick. No duplicate or lost agents are allowed.
Require p95 under 10 ms for samples and admission together, excluding the
oracle, and peak process RSS below 64 MiB. These scripted poses test queue
recovery without measuring vehicle dynamics or presentation.

### Restart with a reserved connector

Use `link.checkpoint(linkID:tick:)` at a committed tick. Save the complete
record alongside physical poses, routes, agent identities and signals in
the same integrity-checked world generation. Assign a new link ID whenever
the ordered junction pair, connector geometry or movement semantics change.

Construct a fresh link and call
`restoreCheckpoint(_:linkID:tick:upstream:downstream:)`. Supply a
`Link.Roster` for each gate from independent world state. Include every
agent in exactly one list. An approaching vehicle with a departure permit
is occupied upstream. After transfer it waits or holds a permit downstream.
A vehicle queued for departure does not own the connector. The receiving
lane is private and can never have an arrival or admission at tick zero.

Both gates must agree on the tick. Each must match its roster, configuration
and capacity. The pair rejects duplicate identities, simultaneous holders
and loss of the dedicated receiving slot. A failure leaves the fresh pair
unused for retry. A success returns replacement active permits and current
queue ages through the overdue lists. Discard previous clearance samples.
No admission or transfer event fires on restore. Resume on a later tick.

The v1 record begins with ASCII `AEGLNK01` and three big-endian UInt64
values for link ID, departure movement and receiving movement. Two
[junction records](#record-v1) follow in order, using local role IDs 0 and
1. Their lengths come from the bounded movement tables and expected rosters.
Maximum size is 15,520 bytes. The record alone cannot detect every change
to a plausible timestamp or verify a body's position. Use the enclosing
checkpoint store for integrity. See [ADR 0249](../adr/0249-linked-restart.md).

The reversed district run restores at tick 3 with a pedestrian holding
the first gate and a car waiting at the second. For separate processes
use the [release probe](#release-probe) and new directories.

```sh
(
  for walkers in 30 50; do
    /usr/bin/time -l "$work/npc-search" --record-linked "$walkers" "$work/link-$walkers" &&
    /usr/bin/time -l "$work/npc-search" --restore-linked "$walkers" "$work/link-$walkers" || exit 1
  done
)
```

Record at tick 7 with walker 6 occupying the first junction and the first
car waiting since tick 2. Reconstruct membership from the fixture schedule.
Require byte-identical re-encoding, no duplicate transfer, the first car
overdue on tick 8, and the same drain ticks and resource ceilings as the
uninterrupted pair. Loading and validating the record including re-encoding
must take at most 50 ms. The fixture checks logical ownership only.
