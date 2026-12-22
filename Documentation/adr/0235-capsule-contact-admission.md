# ADR 0235 — Reject incomplete capsule contacts

## Decision

For #13, keep the [move scratch grant](0234-character-move-scratch.md) and
bound each capsule contact query to 128 raw hits. A valid grant alone cannot
guarantee complete contacts. Jolt can drop or reduce hits and continue moving.

* Count one possible hit per convex leaf, triangle and other capsule. Maintain
  the leaf total on insertion, removal and cloning. When this upper bound
  exceeds 128, check the start pose with the requested heading, the same
  filters and 0.1 m predictive distance. Include sensors and stop counting
  on overflow. Even reducible hits count so admission does not depend on
  which contacts would survive reduction.
* On starting overflow, throw `PhysicsError.capacityReached` before updating
  ground velocity, pose or impulses. Keep the tick pending. Reduce collision
  detail locally and retry. Distant leaves alone do not cause refusal.
* Movement can enter a dense area after admission. A later overflow throws
  `PhysicsError.simulationFailed` and invalidates the world. Discard that
  world and rebuild from known-good state with corrected collision content.
  Retrying on the same world could duplicate impulses. No rollback is implied.

## Dependency and tradeoffs

At Jolt `31563d34c249147beadee0eb61994dc3b65b57bf`, CharacterVirtual's
GetContactsAtPosition replaces the overflow flag after CheckCollision.
The character collision callback runs before that assignment, even with no
peers. Under the world lock it preserves evidence from earlier probes. The
bridge also checks the final flag. Recheck this ordering, hit multiplicity
and the glancing-wall regression on every pin change.

Single insertions can create deep broad-phase trees. A 129-wall cast reached
the 128-entry traversal stack warning and trapped in Jolt's debug DummyTrace.
Rebalance every 32 insertions including clones, allowing for up to three
additional pending siblings per level. This adds periodic work under the
world lock and can change traversal order. It leaves process-wide diagnostic
hooks intact. No guarantee covers arbitrary native allocation failure.

## Storage for periodic rebuilds

Every 32nd successful insertion in a world or clone prepares storage before
broad-phase publication. The triggering body already has a private owner
record. If a reservation fails, destroy that body, remove its record and
leave the rebuild due. Failed clones leave the caller's mapping untouched.
The shared [admission path](0090-physics-world-lifecycle-budget.md) owns
this rollback. It never tries to unwind a partially rebuilt tree.

For the pinned two-layer quad tree, count static and moving records separately.
Each nonempty layer needs one body ID per record. A layer with more than one
body also needs one centre vector per record. Together these require at most
5,120 bytes for 256 bodies. Jolt rounds its node pool up to 256-node pages.
The roots already occupy the first page. If the world can use a second,
reserve one 32,768-byte aligned page even if it might already be resident.
Total temporary reservations per rebuild cannot exceed 37,888 payload bytes,
excluding allocator overhead. They are separate from solver scratch.

Only the rebuilding thread can draw matching size and alignment blocks
during `OptimizeBroadPhase`. Each is an ordinary Jolt allocation transferred
once. Jolt can retain the page and later free it normally. Unused blocks
are released on scope exit. Other requests retain the normal allocator.
This covers the pinned periodic rebuild, excluding incremental tree updates,
other finalization work and general system exhaustion. Recheck the two layers,
`BroadPhaseQuadTree::Init`, `QuadTree::UpdatePrepare`, `BuildTree` and the
fixed-size free list on solver changes.

## Verification

Run `swift test --filter CharacterTraversalTests`, the release
`Scripts/test-jolt-admission.sh` checks and the [room route](../development/room-route.md).
Require exact-limit recovery, unchanged velocity and heading on refusal,
peer accounting, independent cloned compound counts, terminal rejection of
an intermediate overflow even with a clean final flag, and all 120 room
ticks matching the uninterrupted path. These fixtures do not qualify dense
production worlds, cross-version determinism or general crash recovery.

The [isolated control](../../Scripts/test-jolt-clone.cpp) refuses each of
the five reservations at insertions 32 and 256 and seven allocations at the
last cloned body. Require an unchanged source, no partial mapping, full
retry and stepping. Count zero fallback requests in these rebuilds and four
array requests with an empty reservation on the same two-layer world. Check
thread isolation and a one-body rebuild after repeated removal.
