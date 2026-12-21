# ADR 0234 — Bound temporary storage for capsule movement

## Decision

For #13, calculate a separate grant for one Jolt CharacterVirtual move.
Capsule movement and [rigid updates](0233-rigid-step-scratch.md) run serially
under the world lock and reuse the same arena. Each must start with an empty
stack and fit its primary reservation. A host budgeting these operations
sequentially can use the greater of their two bounds. Other worlds still
require their own reservations.

```swift
import AegisPhysics

let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
let grant = PhysicsWorld.characterMoveScratchBoundBytes
func move(_ bytes: Int) throws {
    try world.moveCharacter(actor, horizontalVelocity: [1, 0, 0], headingRadians: 0,
                            seconds: 0.01, scratchBudgetBytes: bytes)
}
do {
    try move(grant - 1)
    preconditionFailure("Short capsule grant accepted")
} catch PhysicsError.capacityReached {
    try move(grant)
}
let state = try world.characterState(of: actor)
precondition(abs(state.transform.position.x - 0.01) < 0.0001)
```

The existing overload supplies the computed grant. Negative byte counts
are invalid. A short grant rejects the call before ground velocity refresh,
heading change, jump or body impulse. A full grant does not override the
existing recovery watermark. Restore the watermark if needed and resubmit
only the refused movement. An accepted move can affect nearby bodies even
before the next rigid step.

## Allocation audit

The [bridge](../../Sources/Physics/CBridge/AegisPhysicsBridge.cpp) targets
Jolt revision `31563d34c249147beadee0eb61994dc3b65b57bf`. Its admission
script checks the pin and tracked edits. Recheck the following sites in
`CharacterVirtual.cpp` and the private constraint layout in
`CharacterVirtual.h` whenever those inputs change.

- ContactCollector accepts up to 128 hits. MoveToContact can add one sweep
  contact. Its list can remain live while UpdateSupportingContact copies
  active contacts. Charge two aligned arrays of 129 CharacterContact values.
- WalkStairs retains up to 129 steep normals while making sequential probes.
  Movement iterations release their local arrays before the next iteration.
- RemoveConflictingContacts emits one key per removed contact. SolveConstraints
  marks rejected contacts before skipping them on subsequent passes. The
  combined ignored list fits the original contact count.
- DetermineConstraints emits at most two planes per contact. Charge 258
  constraints and 258 sorted pointers plus 12 previous-constraint pointers.
  For each private constraint, round the contact pointer, two floats, velocity,
  plane and steep flag separately to the allocator alignment.

## Checks and limits

Run `swift test --filter CharacterTraversalTests` and the [room
route](../development/room-route.md). The release admission script compiles
the bridge in an isolated control linked with the pinned solver. It checks
occupied-stack rejection, reuse and 128 simultaneous floor contacts. The
optional 129th contact is included by analysis, not observed in that test.

This bounds the temporary stack only. It does not guarantee collection of
every contact beyond the hit limit, bound persistent contact storage on the
heap, or recover from a native allocation failure. The hard guard on
unexpected in-flight exhaustion remains. No new qualification is implied.
