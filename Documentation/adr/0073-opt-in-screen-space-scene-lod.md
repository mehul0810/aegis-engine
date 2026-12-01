# ADR 0073: opt-in screen-space scene LOD

**Status:** experimental CPU selection; production LOD acceptance remains open.

## Context

`SceneSnapshotRenderer` resolved a bounded table of immutable meshes and submitted every instance at its logical mesh's full detail. Dense scenes need a way to trade geometric detail against projected error, while the engine still lacks a production importer or automatic LOD builder. A game must be able to author and register its own levels without putting asset paths or game policy in engine Core.

## Decision

Add flat `SceneRenderLODGroup` metadata to the generic Metal renderer. Each group has two to eight ordered levels. The first level must be the group's logical mesh identifier and have zero error. Later levels use distinct registered mesh identifiers and strictly increasing local-space geometric errors, each bounded to 4,096 meters. At most 512 groups may be configured, and every level remains part of the renderer's existing mesh, texture and logical-resource budgets.

The game may pass `maximumProjectedErrorPixels` on an encode call. `nil` preserves the existing full-detail behavior. A finite value from 0 through 64 pixels selects the coarsest level whose estimated projected error is within the budget. The planner uses the target dimensions, view vertical field of view, largest absolute instance scale, and a sphere centered at the mesh pivot that encloses all registered levels. For each level it estimates perspective-projected displacement with `f_max × e × sqrt(d_min² + (ρ + R)²) / (d_min × (d_min − e))`, where `e` is its scaled geometric error plus a coordinate-dependent Float-transform allowance, `R` is the scaled sphere radius inflated for Float arithmetic, `ρ` is the pivot's camera-space distance from the optical axis, and `d_min` is the nearest possible mesh depth. For the current normalized-quaternion vertex transform and four-term camera transform, the allowance uses `16 × gamma(32) × coordinateMagnitude`, where `gamma(n) = n × u / (1 − n × u)` and `u` is Float unit roundoff; coordinate magnitude includes the local camera eye, instance origin and transformed mesh radius. This is a conservative finite-operation estimate for the current path, not a universal guarantee across compilers or GPUs, and must be revalidated when that path changes. It covers off-axis depth displacement and makes the planner fail open in the tested large-local-origin case. If the level can reach the near plane, the bound is non-finite, or projection inputs are invalid, the planner selects full detail. A zero-pixel budget selects full detail.

Selection stays in the CPU submission planner. The existing immutable mesh table continues to own all resolved buffers; no content paths or dynamic code are introduced. The API adds no automatic level generation, hierarchy traversal, transition fade, hysteresis, frustum or occlusion culling, shadow-caster policy, or background asset processing.

## Alternatives

- **Always select by a renderer default:** deferred because acceptable projected error and available levels are game-specific. Existing callers should retain their current detail until they opt in.
- **Generate levels in the runtime:** deferred because there is no production import/build graph or quality gate for authored assets.
- **Move selection to a GPU compute pass:** deferred until generic bounds, indirect submission, resource lifetime, and target-device measurements justify that additional path.

## Consequences

- A game can author a small bounded level set and opt into a camera-relative quality budget using the generic renderer.
- Lower-detail meshes may reduce submitted geometry, but CPU selection, sorting, material binds, and draw calls can offset gains. No speedup is claimed without a same-workload benchmark on target Apple Silicon hardware.
- Level transitions may visibly pop. Games remain responsible for authoring compatible geometry and choosing a stable error policy.
- Current validation combines CPU planner coverage, hosted Metal image readback, and a synthetic paired offscreen benchmark. Native visual review and representative game-scene performance remain open.

## Validation

`swift test --disable-sandbox --filter SceneSnapshotRendererTests` covers type validation, the full-detail default, invalid pixel budgets, distance, target size and FOV changes, nonuniform instance scale, off-axis depth displacement, large-local-origin Float precision fallback, and Metal submission counts when a device is available. The hosted macOS verification run for `7aeb7ca29887535f72dccb07ed13f4920304e0a6` passed the earlier readback test ([run 46473824549](https://github.com/mehul0810/aegis-engine/actions/runs/46473824549)). The `--scene-snapshot-lod-report` benchmark compares a bounded planar fixture at matched resolution and tiers, validates byte-identical full-detail/LOD images and the actual triangle counts before timing, and alternates measured path order. Runner timing is not treated as target-device evidence. These checks do not verify generated LOD quality, native presentation, or production content.

## Reconsider when

An independent consuming game has representative original assets and can compare full-detail and selected-LOD shots in motion. Measure CPU submission and GPU time on the same scene, target configuration and Apple Silicon device; add transition handling only if visible changes or temporal instability warrant it.
