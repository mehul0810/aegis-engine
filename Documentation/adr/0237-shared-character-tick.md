# ADR 0237 — Share one rigid update across character inputs

## Decision

For #13, extend the [single character tick](0236-character-physics-tick.md)
with a bounded list of distinct inputs. Stepping the entire world per actor
advances rigid time repeatedly. Moving actors individually can leave an
earlier impulse applied before a later capsule refuses its starting query.

```swift
import AegisPhysics

let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
let a = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
let b = try world.createCapsuleCharacter(feet: [0, 0, 1], radius: 0.3, cylinderHalfHeight: 0.5)
let inputs = [b, a].map {
    PhysicsCharacterInput(character: $0, horizontalVelocity: [1, 0, 0], headingRadians: 0)
}
try world.step(seconds: 0.01, moving: inputs)
for actor in [a, b] {
    let state = try world.characterState(of: actor)
    precondition(abs(state.transform.position.x - 0.01) < 0.0001)
}
```

Submit one to `PhysicsWorld.maximumCharacters` inputs per tick. Use the rigid
step alone for zero inputs. Omitted controllers remain collision participants
but receive no movement update. Reproduce character creation order on replay.
[Seat handoffs](0253-vehicle-seats.md) can replace native tokens. The bridge
sorts bounded indices using the public creation generations, so
input array order cannot change which capsule moves first. Resolution is
sequential and can favour the first mover. This is not crowd avoidance.

## Admission and failure

The world lock covers handle validation, the shared scratch grant, all moves
and a single rigid update. Temporary input storage is bounded by 16 records
on each side of the bridge. The serial solver phases reuse one stack.
The working watermark applies between ticks. A successful tick that crosses
it must not be replayed.

* Correct invalid, stale, duplicate or foreign inputs before resubmitting.
  A short grant or excess [starting contacts](0235-capsule-contact-admission.md)
  returns `capacityReached` without moving any actor or advancing rigid time.
* Check each pose again as it moves. An earlier capsule can become a new
  neighbour. Once any move has been applied, a later failure invalidates the
  world. Never retry a partially applied batch.
* A valid input plus moving support can exceed the solver velocity limit
  before the first move. As in the single-input API this reports
  `simulationFailed`. If the world remains readable, correct the support
  or input before retry. On terminal failure even state reads fail.
  Rebuild from known-good state when the cause is uncertain.

## Verification

Run `swift test --filter CharacterBatchTests` and the [room route](../development/room-route.md).
Check creation-order contact parity, one rigid contact timeline, a full batch,
refusal before a push, and terminal overflow caused by a new peer.
The room measures two physical controllers in simulation. Its draw checkpoints
belong to the single-character run. There is no paired character rendering
or hardware qualification claim.
