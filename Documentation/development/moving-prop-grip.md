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
two-link digit bindings, with pad points in distal joint coordinates, bend
directions in palm coordinates, allowed joint rotations, and each desired pad
point in prop-local metres. Use appropriately fitted anchors for each
independently authored hand size. The controller owns no rigid bodies or
game rules and does not infer anatomical correctness from anchor data.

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
  body and its optional coupled limits. Never feed the prior grip pose back
  as the next base animation sample.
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
binding and invalid tick rejection. The owner requested draft source
without manual tests or builds; no execution evidence is claimed.

Before qualification, pin an independent consumer with two distinct
fictional hand rigs and ordinary cup and handle assets. Freeze the contact,
penetration, angular, slip, release time, p95 CPU and resident memory budgets.
Check matched visible close/gameplay frames with contact release, target
movement, LOD changes and unload. Compare skinned pad/palm vertices against
the independently transformed object geometry; a numeric rig landmark
measurement alone cannot prove visible contact or physical validity.
Measure the active hand count and frame cost on supported hardware. Keep #191
and #5 open for this evidence and review. No capability maturity is promoted.
