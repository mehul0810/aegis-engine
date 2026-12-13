# ADR 0168: Cook bounded collision geometry and sample wheel contacts

## Status

Experimental for issues #13, #75 and #76. The production qualification gates remain open.

## Context

A box proxy cannot reproduce the slope of an authored road. A center-of-mass
impulse cannot model the roll of a chassis. Games need the point velocity,
surface normal and lever arm at each contact. They also need to distinguish
road geometry from moving bodies and trigger volumes.

## Decision

Keep the pinned Jolt backend and the synchronous world ownership contract in
[ADR 0090](0090-physics-world-lifecycle-budget.md). Use the existing physics
product for all additions. The local frame uses metres, seconds, kilograms,
newtons and radians. Stream or rebase distant sectors outside this local frame.

- Cook stationary indexed triangle surfaces at load time. Each call admits
  3–2,048 vertices and 1–4,096 triangles. Use zero-based indices and
  counterclockwise front faces. Reject missing, oversized or out-of-range
  inputs and any loss of faces during Jolt sanitation. A successful cook
  does not certify watertightness or correct winding.
- Cook dynamic volumes from 4–128 points. Reject hulls with inner radius
  below 1 cm or volume at or below 0.000001 cubic metres. Use the authored
  origin for transforms and Jolt's center of mass for torque. Preserve
  linear-cast collision detection and the body-wide contact surface from
  [ADR 0162](0162-box-contact-surfaces.md). Each local vertex component
  must be finite and within ±1,000 m. Keep cooking outside the frame loop.
- Nearest rays accept a displacement with each component within ±1,000 m.
  Select stationary, dynamic, kinematic and query-only bodies independently.
  Virtual characters are excluded. A miss returns nil. An inside hit has
  distance zero and a normal opposing travel. Equal-distance ordering is
  unspecified. The broad phase skips excluded layers. Each Jolt body stores
  its unique native token, which also keys the Swift record. Cloning assigns
  fresh tokens. Reusing a Jolt slot cannot resurrect an old Swift handle.
- Keep wheel contact sampling stateless. On one executor, transform each
  mount and steering axis into world space, sample all wheels, then apply
  each force times the fixed step as an impulse at the sampled point.
  Step the world once. Never integrate the render delta as a variable physics
  step. The example in [WheelSuspensionTests](../../Tests/Physics/WheelSuspensionTests.swift)
  uses 60 Hz. The caller supplies longitudinal force and lateral resistance.
  The spring and damper can push but cannot pull the chassis into the ground.
  The combined tire demand is limited by the wheel friction coefficient
  times the normal load. The tire coefficient is independent of rigid-body
  friction. Dynamic objects and sensors are excluded from the road query.
  Steep contacts with normal alignment under 0.5 and inside hits are rejected.
- The scratch high-water mark measures aligned use of the existing Jolt
  temporary arena over a world's lifetime. It excludes all other allocations.
  A fresh clone starts with separate accounting. The measurement cannot
  prevent overflow of the fixed allocator.

## Consequences and validation

Run the normal Swift suite, plus the release workload below.

```sh
AEGIS_TEST_PHYSICS_SOAK=1 swift test -c release --filter AegisPhysicsTests
```

The workload recreates a 65-body world three times. Sixty-four bodies share a
floor with a walking and jumping capsule. Repeated impulses keep contacts
active. Compare the final positions and capsule feet with 0.1 mm tolerance.
Report the first run's last 480 steps separately from setup, including the
controller update but excluding impulse submission. Report the scratch peak
and the separate 4,096-ray batch against 256 bodies. These workloads measure
local behavior, not a game frame budget or cross-platform determinism.

## Production acceptance

1. Keep per-sector collision cooking and teardown within a pinned game's
   load, memory and hitch budgets. Validate terrain seams, layer masks and
   high-speed contacts with representative authored geometry. Record failed
   admission and recovery without losing resident collision.
2. Establish a safe scratch exhaustion path and process-global factory
   ownership. Stress concurrent worlds, job cancellation, dense contacts,
   clone/restore, streaming and shutdown. Measure total memory as well as
   arena use. Do not infer allocation safety from the high-water sample.
3. Compare the point tire against a full vehicle constraint on banked roads,
   curbs, moving platforms, changing grip, braking, steering and airborne
   recovery. Model wheel spin, drivetrain and dynamic ground reactions before
   claiming a complete vehicle simulation. Game-owned seat transitions,
   animation and damage need separate acceptance.
4. Freeze workload, thresholds and exact revisions before independent game
   replay. Require physical route captures and review under the
   [qualification contract](../development/capability-qualification-v1.md).

## References

The [Jolt mesh settings](https://jrouwe.github.io/JoltPhysicsDocs/5.3.0/class_mesh_shape_settings.html)
describe sanitation. [Convex hull settings](https://jrouwe.github.io/JoltPhysicsDocs/5.3.0/class_convex_hull_shape_settings.html)
describe point-cloud cooking. [VehicleConstraint](https://jrouwe.github.io/JoltPhysicsDocs/5.3.0/class_vehicle_constraint.html)
provides a comparison for the wheel model. These references inform the design.
The compiled API comes from the exact revision in Package.resolved.
