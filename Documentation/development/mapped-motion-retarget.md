# Explicitly mapped skeletal motion reuse (#170)

The existing same-layout
[`SkeletalClip.retargeted(to:maximumJoints:maximumKeyframes:)`](skinned-mesh.md#transfer-to-the-longer-legged-figure)
remains unchanged. It transfers a take between rigid rigs with the same
joint IDs, order, hierarchy and directions of local offsets. Consumers
that own distinct but compatible rigs can now provide an explicit
`[SkeletalClip.RetargetJoint]` mapping to the overload taking
`mapping:`. Semantic mapping is authored by the consumer, never guessed.

The new route requires a complete bijection of stable joint IDs, aligned
skeleton coordinate conventions (right-handed metres), equivalent mapped
parent links, unit scales and no animated non-root translation. The
target may reorder siblings, relabel joints and use different rest
orientations and proportions. Reusing a skeleton ID for a changed layout
is rejected. Source root displacement is preserved in skeleton-space
metres; target bind offsets remain intact.

At every sampled time, source and target bind global rotations and
source animated global rotations define a transferable rotation delta:
`sourceAnimated * inverse(sourceBind)`. Apply this delta to the target
global bind rotation, then convert back to its mapped parent's current
local frame. Accumulate normalized Double quaternions and convert to the
existing finite Float transform boundary. No new solver, animation
format, platform dependency or skeleton target is needed.

The bake includes both clip endpoints, every source key timestamp and
caller-declared additional samples. A bounded number of complete output
tracks is written; reject excessive source keys, incompatible maps,
invalid samples or output budgets before exposing the result. Locals
between samples use the existing TRS interpolation, so discrete sample
agreement does not imply identical continuous global motion. Choose
additional sample times and contact tolerances before cooking.

`SkinnedMeshPack.encodeRetargeted(source:binding:mapping:body:contactChecks:additionalSampleTimes:limits:)`
feeds the baked result into the existing V1/V2 authoring writer using a
consumer-provided **target** skin binding. Ordinary same-layout retargeting
and pack callers remain unchanged. When supplying the target rigid body,
provide up to 64 independently declared landmark-position checks at
specific clip times. Each finite point target in skeleton-space metres
and maximum distance is part of the caller's acceptance budget; those
times also become bake samples. Missing landmarks, invalid poses and
misses fail before returning data. For V2, the cook validates the
reloaded representation as well. Keep the previous clip and binding
if any gate fails. An optional directed unit `targetAxis` and absolute `maximumAxisAngleRadians` in
0...π must be supplied together; when present the landmark's skeleton-space
axis must also satisfy the frozen angular limit before and after serialization.
Malformed axes or incomplete pairs reject admission before baking.
The checks measure point drift and directed-axis alignment, not twist about
the axis, penetration or contact forces, and never automatically solve contacts. The existing body fitting route can be used separately.

Regression source includes two analytically proportioned destination
rigs with reordered/relabelled joints and altered axes, preserved root
motion, incompatible hierarchy, malformed maps, budget rejection,
unsupported scale/child translation and encoded target contact
acceptance/refusal. No tests or builds have been executed for this draft.

Qualification still requires independently authored representative
clips on multiple compatible rigs, frozen foot/joint trajectory
tolerances, smoothness between output sample times, interruption and
contact-recovery checks, memory/timing measurements in an independent
pinned consumer and physical evidence where applicable. Extra/missing
joints, non-rigid motion, twist-chain redistribution and contact IK
through a whole baked take remain outside this explicit subset. No
capability promotion or human motion quality claim follows from this
draft alone.
