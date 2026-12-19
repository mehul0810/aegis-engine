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
