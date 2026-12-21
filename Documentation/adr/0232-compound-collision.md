# ADR 0232 — Immutable compound colliders

## Decision

For [#13](https://github.com/mehul0810/aegis-engine/issues/13), use Jolt's
StaticCompoundShape for a fixed arrangement of primitives. The shape is
immutable even when its body moves. This preserves one transform, one
collision filter and one lifecycle for a nonconvex object with gaps.
The [world admission contract](0090-physics-world-lifecycle-budget.md)
and [local frame](0168-cooked-physics-and-wheel-contacts.md) still apply.

```swift
import AegisPhysics

let world = try PhysicsWorld(maxBodies: 1)
let body = try world.createCompound(position: [0, 2, 0], parts: [
    .box(offset: [-1, 0, 0], halfExtent: [0.4, 0.2, 0.3]),
    .sphere(offset: [1, 0, 0], radius: 0.25)
], motion: .dynamic, mass: 2)
try world.step(seconds: 1 / 60)
let pose = try world.transform(of: body)
```

Each body takes 2 through `PhysicsWorld.maximumCompoundParts` (16) children,
one surface and one motion mode. The count caps construction and traversal
work per collider. A pair can have up to 256 child combinations. A single
body slot does not imply the cost of a single primitive. Prefer the existing
box or sphere for one child. Nested compounds and per-child materials are
unsupported.

Offsets use body-local metres with absolute components up to 1,000.
Half-extents and radii use 0.05 through 1,000 metres. Box and parent rotations
use xyzw quaternions with squared length in 0.998 through 1.002. Both API
layers check children before constructing the shape. Transform queries return
the authored origin. Jolt uses uniform density and the requested total mass
for dynamic bodies, counting overlapping volumes separately. Point impulses
use the computed center of mass. Contact subshape values are opaque and
manifold reduction can combine contacts. Do not rely on one event per child.

## Acceptance and limits

- Run `swift test --filter PhysicsCompoundTests`. The serial mixed workload
  uses 32 constrained pairs, a split sensor and a split floor. Require all
  64 moving bodies to cross and land within 180 ticks at 60 Hz, no discarded
  events at capacity 512, separation and resting heights within 2 cm, and
  scratch within 16 MiB. A refused thirteenth tick followed by retry must
  produce the same final poses as uninterrupted simulation.
- Run `bash Scripts/test-jolt-admission.sh .build/release` after the release
  build to exercise raw C input rejection and reuse of a single slot.
- Run `aegis-demo --snapshot-interaction-check`. Both slab probes must hit
  the same body within 1 mm of the floor height. The 1,800-tick replay must
  cross the slab boundary in both directions and reproduce the uninterrupted
  trajectory after recovery. `--snapshot-interaction-metal-check` checks
  offscreen movement through the same simulation.

These are local integration checks. They do not qualify dense production
loads, arbitrary compound pairs, solver exhaustion, cross-platform replay,
physical presentation or a new maturity level.
