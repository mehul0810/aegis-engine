# Moving prop grip and release

[Issue #191](https://github.com/mehul0810/aegis-engine/issues/191) already has
the lab's rotating-handle and cup fixtures, `SkeletalBody.fitting` for palm
landmarks and `Skeleton.fittingDigits` for independent two-link digits.
`MovingPropGrip` joins those existing primitives into an opt-in, game-facing
contact lifecycle without changing the default rig or creating another solver.

## Authoring and update

Bind one controller to one authored rigid `SkeletalBody` (256 joints maximum)
and its palm landmark. Provide that landmark's target point and full wrist
orientation in the local frame of the prop. Supply one to five distinct
digit bindings, with pad points in distal joint coordinates, bend directions
in palm coordinates, allowed joint rotations, and each desired pad point in
prop-local metres. Fit the anchors for each hand size and contact surface.
The controller owns no rigid bodies or game rules and does not infer
anatomical correctness from anchor data.

### Fitting a fingertip

The original `DigitAnchor` initializer takes two joints below the palm.
A finger with a third joint can instead supply a `MovingPropGrip.TipBend`.
Both kinds of digit can share a grip. In either case `distal` is the **index**
of the last joint carrying the pad. A palm landmark uses an **ID**.

```swift
guard let bend = MovingPropGrip.TipBend(axis: localHinge, radians: flexion),
      let finger = MovingPropGrip.DigitAnchor(
          distal: tipIndex, pad: localPad, propPoint: objectAnchor,
          palmBendDirection: bendGuide, maximumAngles: firstTwoLimits,
          tipBend: bend
      ) else { return nil }
```

Author the unit hinge axis in the tip's local rest frame. The signed
angle is in −π/2…π/2. With a bend, even zero, the chain must have exactly
three joints below the palm. Place the pad relative to the tip and retain
the rigid bind offsets. At binding the tip transform carries the pad
into the second joint’s frame. The same two-link solver can now aim the folded
chain at the prop. The last angle is prescribed, so the solve needs no
search for a third angle. `maximumAngles` limits the first two joints at
the fitted endpoint. Bind `SkeletalBody.JointLimit` constraints to check
the live animation, full target and transition samples. Even if both
endpoints are within range, a shortest-arc blend can leave that range.
Invalid blends fall back to the validated base or start opening.

Choose the thumb and finger contacts on opposing sides of the actual
object. Check the skinned surface along the approach and release as well
as during the hold. A different profile can leave a visible gap even
when the original anchor error is zero. Author a new set of contacts
when the profile changes.

### Updating a grip

- Call `begin(targetID:)` with a stable nonzero lifetime ID when the game
  requests a new grip. The ID must distinguish an unloaded/despawned object
  from a new lifetime occupying the same slot. The controller admits a new
  binding only from idle.
- At every consecutive simulation tick, provide the unmodified live
  animation pose, a prop pose in the same local skeleton-space frame
  (translation and normalized rigid rotation), and the arm's bend direction.
  Recompute the palm target and full wrist orientation from the current prop
  frame. Transform each prop-local digit anchor into the fitted palm frame,
  then reuse the existing bounded, analytic digit fit. Revalidate the whole
  body and its optional coupled limits. Pad error uses the final joint in
  the returned pose, including during acquisition. Never feed the prior
  grip pose back as the next base animation sample.
- Acquisition eases the local arm subtree over the game-selected 1–240 ticks.
  At full weight, the already sampled endpoint is used directly. Return
  actual palm position, furthest pad and full wrist rotation errors **on the
  returned pose**, including the partial acquisition. Held is reported only
  after all configured residual bounds pass. The rest of the animation
  remains from the live base pose, including other limbs.
- Pass nil for explicit release, unload, or missing prop. A different target
  ID or infeasible reach starts opening rather than changing the attachment.
  The target ID becomes nil immediately. Only the last accepted visual pose
  (at most 256 joint transforms) is retained to ease the arm over the live
  base animation. It neither retains nor predicts a departed prop pose.
  The fade uses 1–240 ticks. If an intermediate release violates the bound
  body limits, fall back to the validated base pose with `invalidBlend`.
  Resupplying a prior prop does not restart a grip; begin a new one explicitly.
- Invalid base pose, tick, or nonfinite arm bend rejects the update without
  consuming state. An absent sample is not contact confirmation. A different
  skeleton identity cannot be used with an existing binding; release and
  rebind explicitly when changing rigs. Graphic LOD changes may use the
  same rig and update ticks without resetting contact state.

This value-state controller is for serial simulation ownership, not physical
constraint admission. The game must still confirm collision and object
ownership, release on invalid results, and keep prop transforms synchronized
with physics. The reported errors examine authored point landmarks and wrist
orientation; they do not measure skinned surface penetration, grip force,
tendon strain, or hardware presentation. A fitted pose is not permission to
attach or move an object.

## Verification scope

`MovingPropGripTests` adds fictional two-hand-size numeric fixtures checking
rotating/translating prop anchors, bounded pose residuals, unrelated joint
preservation, interruption, unreachable targets, reacquisition, duplicate
binding and invalid tick rejection. The mixed two- and three-joint tests
measure the returned pad through a rotated bind, check the release against
the live pose and reject duplicate roots, invalid bends, collapsed reach
vectors and limits that forbid the requested tip angle.

```sh
swift test --filter 'MovingPropGripTests|DigitContactTests|DigitCurlTests'
```

The separate [native grip study](skinned-mesh.md#five-digit-grip) still
uses its own two-joint fixtures. Its cup and handle checks do not exercise
the three-joint option.

Before qualification, pin an independent consumer with two distinct
fictional hand rigs and ordinary cup and handle assets. Freeze the contact,
penetration, angular, slip, release time, p95 CPU and resident memory budgets.
Check matched visible close/gameplay frames with contact release, target
movement, LOD changes and unload. Compare skinned pad/palm vertices against
the independently transformed object geometry; a numeric rig landmark
measurement alone cannot prove visible contact or physical validity.
Measure the active hand count and frame cost on supported hardware. Keep #191
and #5 open for this evidence and review. No capability maturity is promoted.
