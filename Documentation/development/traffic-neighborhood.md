# Shared pedestrian and traffic neighborhoods (#83)

`TrafficNeighborhood` builds an immutable spatial index of the active actors
in a game-selected local frame per simulation tick. The caller provides both
vehicle and pedestrian footprints as existing `NPCLocalAvoidance.Neighbor`
records. No actor type, lane geometry or game rule is imposed by the engine.
Curved vehicle footprints can conservatively use enclosing discs.

The index uses 64-metre cells, at most 4096 unique actor IDs and no more than
512 examined entries per query by default (configurable up to 4096).
The search radius includes the maximum neighbor speed and radius, the
querying actor's footprint and possible displacement. No candidate whose
constant-velocity swept disc could intersect a supported avoidance candidate
is discarded by the broad phase. A crowded query returns `.congested`
without silently dropping neighbors; the consumer must stop/replan, not
execute stale movement. The exact candidate scoring reuses
`NPCLocalAvoidance` with its 64-neighbor limit and stable ID ordering.

Build the index once per tick from a coherent roster, including adjacent
resident cells in the same rebase frame. A consumer must not mutate poses
mid-query and must retain physical collision detection, lane constraints,
`IntersectionControl` permits and its active update budget. Rebuilding is
transactional because malformed, duplicate or excess actor records prevent
construction; no partial index escapes. This does not solve simultaneous
multi-actor avoidance, queue starvation or route handoff automatically.

Regression source checks cross-cell discovery, input-order stability,
congestion, duplicate identities and malformed requests. These are CPU
algorithm checks only. Compiled tests, dense traffic, actual physical
collision, gameplay integration, CPU/GPU/memory tails and independently
pinned physical runs remain unverified; no capability maturity changes.
