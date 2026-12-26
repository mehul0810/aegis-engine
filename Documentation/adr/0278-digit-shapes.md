# ADR 0278: Author a free hand in palm coordinates

## Context

The grip sample fanned its four fingers by directly assigning local
rotations. This assumes their bind frames are aligned and gives a
three-joint hand no reusable way to relax its last joint. Existing
[pad contacts](../../Sources/Core/DigitContact.swift) model two rigid
links closing on an object. A free hand has no such target.

## Decision

Build each free shape relative to rest on a rigid skeletal body. The
caller supplies two or three angles, a spread at the base and two axes
in the rest palm frame. Carry the bend axis through the original bind
rotations. Applying the moving parent frame a second time would cancel
the bends at earlier joints. Validate body limits on the input,
complete shape and interpolated proposal. Share the contact code's
rotation blend so local translations stay exact. Preserve identical
translation keys in the [common sampler](../../Sources/Core/Skeleton.swift)
as well. A rotation-only transition could otherwise round a fixed
offset by one ULP and make the next rigid fit fail.

## Consequences

A change to the wrist or the length of a phalanx need not change the
angle controls. The caller still supplies axes, angles, per-finger
timing and a valid transition to the contact solve. The operation
cannot determine forces, hand proportions or clearance from neighbouring
surfaces. Check these separately. The [grip study](../development/skinned-mesh.md#shaping-the-hand-before-contact)
keeps its existing attachment, release, camera and replay checks.
