# ADR 0236 — Admit a capsule and rigid step together

## Decision

For #13, use `PhysicsWorld.step(seconds:moving:horizontalVelocity:headingRadians:jumpSpeed:scratchBudgetBytes:)`
when a fixed tick consists of one capsule input followed by one update of
the entire rigid world. Calling [moveCharacter](0234-character-move-scratch.md)
first can transfer an impulse even if a separate [rigid step](0233-rigid-step-scratch.md)
then refuses its grant. Repeating both calls would repeat that input.

The combined call holds the world lock through both phases and checks the
shared grant before movement. The temporary stack is reused serially, so
the grant is the larger bound. The working watermark controls admission
to the tick. Crossing it while moving permits the already funded tick to
finish and prevents the next tick until the working limit is restored.
No extra arena is reserved.

```swift
import AegisPhysics

let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
let grant = PhysicsWorld.characterStepScratchBoundBytes
let initial = try world.characterState(of: actor)
func tick(_ bytes: Int) throws {
    try world.step(seconds: 1 / 60, moving: actor, horizontalVelocity: [3, 0, 0],
                   headingRadians: 0, scratchBudgetBytes: bytes)
}
do {
    try tick(grant - 1)
    preconditionFailure("Short tick grant accepted")
} catch PhysicsError.capacityReached {
    let refused = try world.characterState(of: actor)
    precondition(refused == initial)
    try tick(grant)
}
let moved = try world.characterState(of: actor)
precondition(abs(moved.transform.position.x - 0.05) < 0.0001)
```

## Caller responsibilities

Keep input pending until success. On capacity refusal, check the grant,
working limit and [local collision detail](0235-capsule-contact-admission.md)
before retry. A simulation failure requires rebuilding from known-good state.
The operation provides no rollback after a native failure.

The [room route](../development/room-route.md) stages a value copy of its
clock for one due tick and commits it after success. A host catching up
multiple ticks must track accepted ticks individually. Do not replay
previous successes or call the combined API once per actor. For multiple
capsules use [one shared tick](0237-shared-character-tick.md). Other world
mutations and external game state remain outside this admission contract.
