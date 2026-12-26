# ADR 0274: Drive a fitted portrait from the shared character pose

## Context

[Multipart characters](0270-character-lab.md) share a skeleton and a
shadow map. A face also needs measurements in the neutral mesh, a
consistent gaze and lid aperture, and skin detail that stays attached as
the actor turns. A material name alone cannot supply those measurements.
A secondary guide already includes the animated skin transform. Adding
its world displacement directly to a bind vertex applies the wrong rotation.

## Decision

Keep the character, authoring data and clip selection with the caller.
[PortraitAnatomy](../../Sources/Core/PortraitAnatomy.swift) describes a
measured Y-up head in metres. Evaluate facial samples and optional
[attention responses](../../Sources/Core/PortraitActing.swift) in Core.
Both eye rotations share a fixation. Lids, lashes and the tear margin
share a closure function. A bounded, optional per-eye profile adjusts
both margins and lash roots without displacing the globe. Open profiles
meet at the corners and blend to a common closed seam. Separate upper
and lower dental surfaces allow
jaw opening and tongue movement under a lip seal.

Use an optional [PortraitRig](../../Sources/Render/PortraitRig.swift)
on the serial snapshot renderer. The caller associates existing part IDs
with regions and compatible finishes. Keep one immutable bind stream per
part. Validate all candidate edits before replacing any skin input. Derive
shading coordinates from the neutral stream so expressions move the
geometry without sliding the pigment, pore field or cloth weave. Charge
the two optional atlas mip chains to the existing texture and byte budgets.

The [source shader](../../Shaders/Geometry/Portrait.metal) filters
pigment at different channel radii and uses measured thickness where
available. The key, shadow receivers, scene blockers and atmosphere also
apply to the additional optical response. Fitted skin estimates sky energy
by roughness for both the substrate and the surface film. It filters
microdetail with the bind-space pixel footprint. Optional
[local visibility](../development/character-lab.md#shading-a-fitted-face)
uses the spare component of the existing bind stream for persistent
cavities, separate from direct shadows. The optional 2× reduction uses
caller-owned targets and a separate fullscreen draw.

An optional [comb chart](../development/character-lab.md#combing-a-fitted-portrait)
steers the fibre response on a hair partition independently of pigment
and coverage. The chart uses spare bind components, including the
visibility channel that only skin can consume. Hair triangles carry a
single surface type. The skin can separately use a calibrated fraction
of light under the roots. Neither operation changes cutout coverage.

Linear skinning remains the default. A rigid dual-quaternion fit selects
one deformation for the whole actor. For linear fits only, invert the
weighted joint basis to convert the accepted displacement of a
[secondary guide](../development/secondary-surface.md) into a local
contour. Reject stale poses, ill-conditioned solves and moved pins.

The [corrective path](../development/pose-correctives.md) binds author
targets to the final partition and consumes the same skeleton pose at
update and draw. Stage the changed vertices and crease channels together
so a failed garment edit cannot leave a face wearing the next expression.
One optional linear texture packs up to four wrinkle masks. Charge its
mip chain and retain the expression-only path for lower detail.

## Consequences

Existing scene packs and the ACL viewer keep their original layouts.
No pack can enable the fine triangle policy. The caller opts in at
ingestion and during editing. The renderer still limits a character to
24 parts, 4,096 vertices per part and 256 common joints. A rejected edit
leaves the previous fit available for the next frame.

This experimental path relies on calibrated seams, rigid attachments,
authored maps and compatible topology. Check the fit in a moving camera
and under multiple keys. A silhouette gap, joint flip or broken lip seal
can pass a geometry budget. The optical model approximates scattering,
refraction and reflected light. It provides no measured likeness or
display qualification. See the [integration notes](../development/character-lab.md#fitted-portraits).
