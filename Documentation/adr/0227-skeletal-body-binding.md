# ADR 0227: Bind segment masses and oriented landmarks to an existing skeleton

## Decision

An optional [SkeletalBody](../../Sources/Core/SkeletalBody.swift) associates
game-authored rigid segment data with the existing ordered rig. Use stable
joint IDs and skeleton identity. Follow the frame convention illustrated by
the [OpenSim body definitions](https://github.com/opensim-org/opensim-core/blob/main/OpenSim/Simulation/SimbodyEngine/Body.h)
for segment mass centres. Evaluate the centre of the assembly in skeleton
space. The library has no dependency on OpenSim, its models or a particular
human population.

Keep asset provenance, landmark semantics and mass assignments in the
authoring project. In version 1 the caller supplies the declared total mass,
segment weights and local centres, landmark points and unit directions.
The data can describe either side independently. Explicitly distinguish
authored inputs from references identified in a caller-owned catalog.
Never infer mass from bone length or a mesh. Bind a new definition when
proportions change. Use fresh skeleton IDs for incompatible rig layouts.

## Consequences

The optional binding checks rigid unit scale and the segment total,
accepts helper joints without mass and samples the accepted pose once.
Existing skeletons and asset formats are unchanged. Existing playback
without this binding still supports scale.

The [motion lab](../development/skinned-mesh.md#diagnostic-body-measurements)
owns its two authored variants. No anatomical survey or medical model was
used to assign those weights. Segment inertias, general joint coupling, muscle
simulation, dynamic stability, scanned references, cross-tool interchange
and independent game validation remain open.

## Addendum for #199

The optional [joint limits](../development/skinned-mesh.md#coupled-joint-limits)
use the same skeleton, provenance and sample boundary. A parent can drive
its child's allowable twist through a linear relation. Restricting this to
direct parents avoids a second graph and preserves the existing evaluation
order. An invalid candidate fails before publication. The binding does
not drive physics constraints or infer joint ranges from a mesh.

### Pack integration

The [optional V2 rig pack](../development/skinned-mesh.md#optional-body-in-version-2)
binds a body to its ordered joint table and checks authored samples through
the runtime evaluator. A separate pack version ensures older readers refuse
the asset instead of silently discarding its constraints. The V1 writer
and existing body-free fixtures retain their format. Games still own
reference verification and admission of procedural and retargeted poses.
