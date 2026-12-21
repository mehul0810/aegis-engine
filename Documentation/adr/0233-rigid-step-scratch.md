# ADR 0233 — Bound Jolt scratch before a rigid step

## Decision

For #13, retain [the funded stack](0231-contiguous-physics-scratch.md).
The bridge computes a conservative byte bound for one rigid update from
the pinned types and the same limits used by world creation and admission.
Compilation requires the bound to fit the primary arena. The native step
also requires an empty stack before selecting jobs or advancing contacts.

A host can refuse a tick before its first allocation, including the first
tick in a new world. The following example uses the public physics product.

```swift
import AegisPhysics

let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
let ball = try world.createSphere(position: .zero, radius: 0.25, motion: .dynamic)
let grant = PhysicsWorld.rigidStepScratchBoundBytes
let input = (body: ball, value: SIMD3<Float>(1, 0, 0))
do {
    try world.step(seconds: 0.01, scratchBudgetBytes: grant - 1, applyingImpulse: input)
    preconditionFailure("Insufficient grant accepted")
} catch PhysicsError.capacityReached {
    try world.step(seconds: 0.01, scratchBudgetBytes: grant, applyingImpulse: input)
}
let pose = try world.transform(of: ball)
precondition(abs(pose.position.x - 0.01) < 0.0001)
```

The grant limits temporary solver use. It does not resize the reservation.
A negative grant is invalid. A nonnegative grant below the bound refuses
the call without consuming the impulse. Even an empty world uses the same
conservative admission rule. Existing overloads use the computed grant.
The independent `setScratchWorkingLimit` watermark still permits completion
of an admitted operation and can block subsequent calls. Check
`needsScratchRecovery` before resubmitting a refused input. Never repeat
a completed tick. Separate impulse calls are immediate.

## Allocation audit

Applies to Jolt 5.6.0 at `31563d34c249147beadee0eb61994dc3b65b57bf`.
The [implementation](../../Sources/Physics/CBridge/AegisPhysicsBridge.cpp)
rounds each allocation separately to Jolt's vector alignment and sums even
blocks that need not overlap. It uses the following source inventory.

| Owner | Maximum charged to this stack |
| --- | --- |
| PhysicsUpdateContext and PhysicsSystem | One step using Jolt Array's exact resize, 16,384 shared body pairs, 64 active joint pointers. Job handles are inline. |
| ContactConstraintManager | 2,048 maximum-sized constraints and their offsets. |
| IslandBuilder | Contact and joint links and indices, 256 active body IDs, three end arrays with sentinels, sort order and counts, position iterations and enabled diagnostic arrays. At most one island per active body. |
| LargeIslandSplitter | Per-body masks, two index arrays for 2,112 links and at most 16 disjoint splits of at least 128 links each. |
| PhysicsSystem continuous collision detection | Up to 256 swept body records, active index mappings and sorted pointers. |

Revisit the inventory before changing the pin, geometry admission limits,
collision step count, container implementation or supported body types.
The release admission script checks the checkout revision and tracked edits.
Neither a version check nor an observed high-water mark alone proves a bound.
The formula uses internal layouts only within the private C++ bridge.

## Verification and exclusions

Run `swift test --filter PhysicsExecutionTests` for exact-grant retry, a
256-body grid with 64 joints and 480 neighbouring pairs, and 255 concurrent
linear casts against a thin wall. Record actual worker use. Run
`bash Scripts/test-jolt-admission.sh .build/release` after a release build
for the occupied-stack refusal. The release `aegis-demo --snapshot-interaction-check`
compares 1,800 ticks with and without an underfunded first launch and a
later watermark refusal.

This bound excludes CharacterVirtual movement, shape cooking, general heap
allocations, job stacks, soft bodies and foreign modifications. Solver table
overflow and native allocation failures remain separate hazards. Actual
in-flight exhaustion is still fatal. No general recovery or hardware
qualification follows from these controls.
