# ADR 0279: Distinguish wet woven fabric from coated surfaces

## Context

A water film over a dielectric gives sharp highlights even on a coarse
sleeve. A porous textile also darkens as it soaks up water. A character
may wear both absorbent fabric and coated accessories using the same
[portrait renderer](0274-fitted-portrait.md).

## Decision

The caller can select a [weave](../development/pose-correctives.md#woven-garments)
per garment part. Use the existing bind position and bind normal to
anchor its threads independently of the colour UV atlas. Fade the relief
before a thread becomes narrower than two output samples. Keep a coarse
dye and crease field. Control water uptake with the actor's retained
fabric channel, including after the actor enters shelter.

For the key, mix the rough dielectric response with a bounded, fixed
width Charlie lobe using Neubelt visibility. The [Filament cloth
model](https://google.github.io/filament/Filament.md) discusses the
angular response. Both terms share the existing skin shadow and scene
blockers. For the sky gradient, fit the lobe's return under a uniform
hemisphere and use the existing direction filter. Keep local lights on
the rough dielectric. Apply haze to the combined light once.

## Consequences

One extra four-float field travels with each source portrait draw. There
is no new texture, mesh, library entry point or additional draw. A
[synthetic patch](../../Tests/Rendering/PortraitRigTests.swift) compares
the sky fit with numerical integration. The method does not model yarn
motion, fibre anisotropy, separate warps in a cut pattern, or transport
between layers. Pose-dependent folds require authored shape or
[secondary motion](../development/secondary-surface.md).
