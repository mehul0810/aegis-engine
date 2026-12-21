# ADR 0238 — Commit NPC decisions after movement admission

## Decision

For #82, keep the active group's search cursor, memories and frontiers
inside the existing value-owned decision batch. Provide a throwing
`applying` overload to consume the staged report before those values are
published. Games own the mapping to controller inputs. Core has no physics
dependency. The existing overload still commits immediately.

This public example uses a two-cell corridor and one sound. A short
grant must leave the same tick available to the caller.

```swift
import AegisCore
import AegisPhysics

let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
guard let grid = NPCNavigationGrid(revision: 1, width: 2, height: 1, walkable: [true, true], blockers: []),
      let mind = NPCDecision(memoryCapacity: 1, memoryTicks: 30, sightRadius: 2, cosHalfFOV: 0)
else { throw NPCDecision.Failure.invalidInput }
var actors: [UInt64: NPCDecision] = [1: mind]
var batch = NPCDecisionBatch()
let sound = NPCDecision.Stimulus(id: 2, cell: [1, 0], visible: false, hearingRadius: 2, strength: 1)
@MainActor func step(_ bytes: Int) throws {
    _ = try batch.advance(tick: 1, actors: &actors, maximumSearches: 1, maximumExpansions: 2,
        input: { _ in .init(observer: .zero, facing: [1, 0], stimuli: [sound], grid: grid) },
        hasLineOfSight: { _, _, _ in false }, utility: { _, item, _ in item.strength },
        applying: { report in
            guard report.decisions[1]?.route == .path([.zero, [1, 0]]) else {
                throw NPCDecision.Failure.invalidInput
            }
            try world.step(seconds: 0.01, moving: actor, horizontalVelocity: [1, 0, 0],
                           headingRadians: 0, scratchBudgetBytes: bytes)
        })
}
let grant = PhysicsWorld.characterStepScratchBoundBytes
do {
    try step(grant - 1)
    preconditionFailure("Short grant accepted")
} catch PhysicsError.capacityReached {
    precondition(actors[1]?.knowledge(in: 1) == nil)
    try step(grant)
}
let state = try world.characterState(of: actor)
precondition(actors[1]?.knowledge(in: 1)?.tick == 1 && abs(state.transform.position.x - 0.01) < 0.0001)
```

## Restart at a committed tick

For #200, let the game save a [compact replay recipe](../development/living-world.md#active-search-restart)
alongside knowledge. Retain the service cursor to avoid favoring low IDs
on every restart. Replay the original breadth-first search up to its saved
expansion count, or to completion for a cached path. The fixed neighbor
order also selects the same shortest suffix from a later path cell.
Keep parent tables out of saves and never install unverified edges.
Reconstruction costs bounded load-time work. Version the game record
if traversal order changes. Dormant actors still age and replan normally.

Keep the [versioned navigation record](../development/living-world.md#navigation-record-v1)
in Assets, alongside the existing world-page codec. The original benchmark
could infer all coordinates from a single lane. Games need distinct
endpoints and revisions for each actor. Embedding a bounded subrecord
in the existing transaction preserves the page format and lets the game
bind it to a content version. The engine never restores a serialized
frontier or grants knowledge from an unobserved event.

## Limits

Keep one serial owner. Prepare all fallible work before the external step.
After that step succeeds, return without throwing. No external rollback
is possible. Preserve the pending clock input and use the [physics failure
contract](0237-shared-character-tick.md) to distinguish refusal from a
terminal failure. A batch can sense up to 64 actors, but a physics world
accepts at most 16 capsule inputs. Select active controllers before applying
the report. Never split one tick into several rigid steps.

The [room replay](../development/room-route.md) uses an authored grid,
stationary wall rays and an eye-height disc for peer occlusion. This is a
bounded integration. Arbitrary 3D visibility, streamed navigation meshes
and population-scale performance need separate evidence.
