# ADR 0253 — Reserve the driver while a parked vehicle changes control

## Decision

For #76 use the existing `VehicleSeat` candidate selection inside
`PhysicsWorld`. The world owns one driver per dynamic chassis. A copy of
a game-owned seat cannot authorize movement. The game owns identity,
input routing, locks, animation and the authored doorway.

* Pass the live character and chassis to `enterVehicle(_:character:seatFeet:maximumDistance:)`.
  The anchor is a **feet position** in chassis-local metres. Use a level
  parking surface. Linear and angular speeds must each be at most 0.05
  (m/s and rad/s). The configured reach is 0.01 to 8 m.
* On success, route input to the vehicle while `driver(of:)` matches
  the character. Walking, querying the suspended capsule and removing
  that character fail with `invalidCharacter`. The world reserves its
  slot within the 16-character budget. Occupied unload fails with
  `invalidInput`. Defer streaming removal and retry after a safe exit.
  World cloning still refuses characters, including seated ones.
* Call `exitVehicle(_:character:offsets:maximumDistance:)` with one to
  eight ordered **offsets from the anchor** in chassis axes. A nil result
  retains control. A successful exit returns world-space feet, restores
  the original public handle and capsule settings including floor snap,
  and starts at rest facing +Z. Supply heading at the next walking tick.
  A failed allocation leaves the driver seated for retry. A failed world
  still requires rebuilding. Stale chassis handles throw `invalidBody`.

The world lock covers checks and transfer. A suspended capsule leaves the
native collision list so its old position cannot obstruct another walker.
Reactivation creates a fresh native token. Preserve the original Swift
generation for [batch order](0237-shared-character-tick.md). Existing C
callers without ordering keys retain native creation order.

## Limits

Check the exterior standing capsule against all solid bodies including the
car and require a central stationary ground hit within 8 cm below the feet
(up Y at least 0.999 and within the character slope limit). Check the
interior and straight sweep with the chassis excluded, using the pinned
Jolt capsule centre padding of 2 cm and both mesh windings. Author door
obstructions separately from the chassis. Sensors do not block. Reject
overlapping horizontal projections of other virtual characters even on
different floors. At most 15 peers can participate per candidate.

This covers a parked driver's clear corridor. A single ground ray cannot
prove footing across a ledge. Games must choose stable walkable surfaces
and trusted anchors, serialize simulation ticks and prevent conflicting
input. Moving exits, passenger assignment, full-body animation and
streaming occupied cars across worlds remain separate.

## Preview before opening a door

A game can call `PhysicsWorld.canEnterVehicle` before animating entry or
`PhysicsWorld.previewVehicleExit` before animating exit. They accept the
same parameters as the corresponding transfer and run the same locked
checks. The exit preview tests a value copy of the seat. Neither preview
moves the character, allocates a replacement capsule or reserves a path.
A clear path can become blocked during animation.

When animating a specific door, pass only its offset to the final exit.
Keep the current controller until the transfer succeeds. If it refuses,
retain that controller and reverse the animation. The game must check the
panel sweep separately from the capsule corridor. The
[hinged coupe example](../development/interaction-lab.md#hinged-driver-door)
uses an authored level yard with no moving obstacles.
