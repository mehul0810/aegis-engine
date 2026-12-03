# ADR 0078: Reflect a scene view across a caller-owned plane

## Context

A game with a level wet surface can use a mirrored render of its local scene for stable parallax and coverage. Camera and scene placement already live outside Metal. The game owns the reflective surface, update policy and lighting.

## Decision

Provide `PlanarReflectionView` in AegisCore. It right-multiplies the original world-to-clip matrix by a world-space reflection, returns the reflected eye and inverse projection, and supplies a normalized world-space clip equation. Keep the positive half space. Apply the clip offset only to the clipping equation so the receiver still projects to the same screen coordinate. Geometry winding reverses. The caller supplies a consistent camera transform and eye, and places the camera on the retained side.

Keep capture texture formats, resource budgets, surface eligibility and compositing in the consuming renderer. Use the same origin for the plane and submitted geometry. A perspective camera can project receiver points with the original view and look up the corresponding reflected view pixels. Use the existing graphics API to clip primitives. A [Metal user clip distance](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf#page=143) is one option.

## Validation

Unit tests compare receiver projection, geometry and eye reflection, inverse projection, winding and invalid inputs. Rendered acceptance requires matching dry and wet views, occlusion and motion evidence, and measurement of the second scene submission on the installed GPU.
