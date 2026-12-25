# Explicit local-frame precision contract (#71)

WorldPosition.LocalFrame is an opt-in metre-based translation into a
caller-selected origin, with finite per-axis range and Float quantization
error bounds. No global world extent is imposed. Use the same frame for
SceneRenderPose.localPosition(in:) and qualified WorldSectorWindow
localOrigin(for:in:) before committing a new resident window. Local
consumer physics/navigation coordinates may use localPosition(of:) directly.
Rebase existing Float points directly using the difference of Double origins
instead of adding the point to a large absolute coordinate and subtracting
again. This preserves sub-ULP local offsets in supported ranges.

Each comparison is constant work with no additional dynamic allocations.
An invalid conversion returns nil; callers must retain prior valid state or
defer admission. Bounds only cover conversion of represented Double values;
they cannot restore precision already lost in input positions, nor establish
a general transform, rotation, scale, collision or navigation error bound.
Keep one stable world axis basis; existing render orientation/interpolation
and scale contracts are unchanged.

Regression source covers render/sector agreement, precision rejection,
qualified resident lookup, sub-ULP rebase and invalid input. Tests/builds
were not executed. Integrated multi-subsystem rebase, authored reference
transforms, physical consumer capture and timing/memory evidence remain.
