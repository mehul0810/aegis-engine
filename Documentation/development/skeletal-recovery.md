# Contact-gated recovery from a physical pose (#80)

The existing rigid-body RagdollSkeleton owns constrained body/joint
blending and exports parent-local bone poses. SkeletalClipPlayer owns
ordinary clip selection, smooth fade and playback continuity. SkeletalBody
owns landmark mapping, bounded two-chain fitting and projected support
margin. SkeletalRecovery connects these existing contracts for a
kinematic recovery/handoff; it neither creates another physics solver nor
infers a consumer's physical body or controller ownership.

The caller converts its accepted physical parent-local poses (for
example from RagdollSkeleton.blendedLocalPose at physical weight one)
into the exact corresponding Skeleton.Transform values in the animation
rig's local frame. The caller owns the body-to-joint mapping, root
alignment and conversion from the local physics origin. Use
Skeleton.pose(localTransforms:) on the intended rig. If the resulting
pose violates finite/rigid body admission or its configured joint limits,
recovery refuses rather than silently repairing the initial physical pose.

Construct SkeletalRecovery with that pose, the body's accepted profile,
an ordered bounded set of recovery clips (up to 32 and 8192 total keys),
a selected clip/offset, a positive fade, and frozen limits. The existing
player starts the fade from the physical local pose, preserving the
initial visible pose. All clips and contacts must already use the same
consumer-selected local skeleton frame. No implicit root snapping, clip
selection heuristic or arbitrary physical-to-world repositioning occurs.

For each accepted fixed tick (0.000001...0.1 seconds), advance the
recovery and supply at most two explicit, distinct landmark contact
targets in that local frame when required. The existing body's fitting
method solves the declared contacts and checks accepted point/angular
tolerances and joint limits. Supply the desired tip orientation, for
example aligned to a slope by the consumer. A failed fit does not
advance the clip/fade or publish a new pose. Also gate the actual fitted
root displacement (total for this recovery segment and per-step speed)
and each joint's angular rate and non-root local translation speed relative
to the last emitted pose, so a discontinuous procedural correction cannot be hidden behind a smooth
authored fade.

The returned candidate is ready for controller handoff only when the
clip has reached its clamped end, the fade has completed, the frozen
minimum required contact count is present and valid, and any required
projected support margin can be checked from the caller's independent
support points in the same frame. The XZ support hull is a geometric
check, not a physical balance, contact force or slope-friction guarantee.
A missing handoff condition refuses that step, allowing retry or
redirection of the recovery rather than prematurely transferring
controller ownership. The game owns any actual controller/ragdoll
activation, collision and movement handoff.

When the interaction changes, redirect to an existing clip and offset
with a positive fade; its source is the last actually emitted pose
(including contact fitting), not the stale raw animation sample.
A new recovery segment starts its own root-travel budget. A failed
redirection keeps the current visible pose and player. Keep recovery in
the serialized accepted gameplay tick or advance a copy and publish
only on success.

Regression source covers physical-pose acquisition, contact and support
handoff gates, retry after refusal, slope-oriented target, interruption
from the visible pose, incompatible rig and root/contact failures.
No tests or builds have been run for this draft.

Remaining #80 qualification: consumer-specific motion selection and
controller integration, actual physics pose mappings, full standing and
interrupted interaction route, dynamic balance and slope/contact
correction, cross-actor costs and independently pinned physical evidence.
No active ragdoll drive, physical stability or production animation
quality claim follows from this kinematic handoff.
