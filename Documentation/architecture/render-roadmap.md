# Metal renderer roadmap

Target Apple GPU tile memory and unified memory, not a literal port of a conventional desktop pipeline. Keep a reproducible baseline, compare alternatives on the same scene, and choose pass fusion, attachment lifetimes and scaling mode using hardware evidence.

## Intended frame flow

Prepare camera, snapshots and residency → GPU visibility and LOD → instancing/skinning → PBR and geometry data → lighting/shadows/indirect → screen-space/probe reflections → water, clouds, atmosphere and particles → temporal reconstruction → exposure, tone mapping, bloom and grading → native-resolution UI and presentation. Some stages may share a pass; the graph must not force avoidable memory traffic.

| Priority | Planned milestones |
| --- | --- |
| P0 foundation | REN-001 Metal device/queues; REN-002 drawable/presentation; REN-003 GPU resource lifecycle; REN-004 render graph; REN-005 shader compilation and pipeline caching; REN-006 camera/projection; REN-007 HDR; REN-008 PBR; REN-009 tile-aware deferred or hybrid lighting; REN-010 directional/local lights; REN-011 cascaded shadows; REN-012 image-based lighting; REN-013 GPU frustum/occlusion culling; REN-014 instancing; REN-015 hierarchical LOD; REN-016 motion vectors/history; REN-017 MetalFX; REN-018 dynamic resolution. |
| P1 production slice | REN-019 GI probes; REN-020 SSAO; REN-021 SSR; REN-022 reflection probe blending; REN-023 contact shadows; REN-024 skin scattering; REN-025 hair/vegetation; REN-026 layered automotive materials; REN-027 volumetric fog; REN-028 atmospheric scattering; REN-029 water; REN-030 GPU particles; REN-031 motion blur/DOF; REN-032 graded exposure. |
| P2 measured upgrades | REN-033 virtual geometry; REN-034 virtual textures; REN-035 advanced dynamic GI; REN-036 hardware ray tracing; REN-037 hair strands; REN-038 neural rendering. |

The current lab exercises device/queues, a basic camera and instancing. Its benchmark checks a bounded allocation plan and reports the physical device working-set recommendation; this is not production memory residency management. Drawable presentation exists but must be verified in a visible window; there is no complete render graph, production material pipeline, temporal reconstruction, or M1 Max 4K/60 performance proof yet. REN-007 now has an opt-in offscreen reference: the street renders to linear RGBA16Float, highlights above 1.0 survive, and a Reinhard pass resolves into an sRGB SDR texture. It does not enable an HDR display, change the interactive default, or commit to this pass layout. See [Apple’s Metal pixel-format reference](https://developer.apple.com/documentation/metal/mtlpixelformat).

## Visual and hardware bar

Validate shots in motion across exteriors, wet weather, characters, vehicles, interiors, and water/atmosphere. Look for believable surfaces and silhouette, natural skin and hair, layered paint/glass, natural interior light, and coherent reflections and atmospheric depth. Third-party art references are direction only, not game assets, screenshots or benchmark evidence.

The planned M1 Max path uses PBR, HDR and temporal reconstruction, practical probe GI and screen-space/probe reflections, adaptive LOD and volumetrics, and optimized hair cards. Other devices may use different quality settings or effects where supported and measured, without gating gameplay. Planned frame-rate targets vary from 30 to 120 FPS with device and display capabilities; actual tiers and runtime selection are not implemented or validated. Check API availability and queried GPU capabilities separately; the support floor for other devices remains to be determined. Preserve visible 4K output and UI sharpness on the target; compare native and upscaled output over the same motion on a physical M1 Max with 32 GB unified memory.

REN-010 now has a bounded, optional local point light for the reference scene. It is analytic and unshadowed; the caller supplies a world-space region to confine direct light to a room. This is not a substitute for static or dynamic occlusion, indirect lighting, or a multi-light production pass.

REN-011 has one opt-in directional depth map. Its optional view-target anchor snaps translation in the light plane while retaining the fixed depth interval. An independent option controls the bounded shadow filter. Synthetic caster tests verify coverage; cascade splits, transitions, and production scenes remain open. See [the shadow decision](../adr/0006-directional-shadow-reference.md).

REN-012 retains an opt-in analytic two-color environment reference and now has an opt-in diffuse image-probe path: a bounded linear-RGB equirectangular input is reduced to nine cosine-convolved SH coefficients for the existing PBR mesh, selected mapped frontage and instanced paths. CPU sphere integration, a native-host Metal readback and an M1 Max offscreen material comparison validate the diffuse response. The native lab can load a bounded linear-sRGB RGBE file. Specular image lighting, probe residency/blending and visible gameplay acceptance remain open. The prefiltered specular experiments remain rejected; see [the diffuse probe decision](../adr/0021-diffuse-image-probe.md), [the prefilter evaluation](../adr/0018-prefiltered-probe-evaluation.md), and [the capability audit](render-capability-audit.md).

REN-013 has a bounded, opt-in CPU frustum reference for static street instances. It leaves shadow casters intact and does not implement GPU culling or occlusion. See [the visibility decision](../adr/0008-cpu-frustum-visibility-reference.md).

REN-016 has an opt-in serial static-motion diagnostic with explicit transform invalidation and a separately opt-in depth/identity eligibility reference with strict and conservative subpixel sampling policies. A [planar sampling experiment](../adr/0013-analytic-jitter-reference.md) evaluates jitter against an analytic box reference, and a [separate street-renderer experiment](../adr/0014-street-temporal-reference.md) uses a convergence-tested same-resolution reference. Both are benchmark-only. A [fixed synthetic-car reference](../adr/0015-rigid-motion-reference.md) separately validates rigid-object vectors against prior generated transforms and tests sampled previous visibility; it is not a general actor identity or a production motion path. Other moving and decorative geometry remains unsupported, and production temporal color history or reconstruction does not exist. See [the motion decision](../adr/0009-static-motion-diagnostic.md) and [history decision](../adr/0010-static-depth-identity-reference.md).

REN-017 has a [bounded offscreen MetalFX pilot](../adr/0016-metalfx-offscreen-pilot.md) using actual synthetic static and fixed-car motion. Its raw reveal result and current-only fallback expose unresolved history, identity and quality constraints. No MetalFX path is enabled in the renderer or native host.

REN-008 now has an opt-in metallic–roughness reference for one static decorative mesh and three fixed groups of instanced lab surfaces: road, structure shells and vehicle body. The decorative mesh accepts bounded sRGB base color, linear metallic–roughness data and tangent-space normal maps with basic mip filtering; the fixed instanced groups use scalar factors, and one separately selected exterior frontage, including a supported room's street-facing wall segments and lintel, can use bounded base-color and metallic–roughness textures. Same-frame synthetic Metal readbacks check material response, minification, group independence, color conversion and HDR tone mapping. This is a foundation, not a completed PBR renderer: normal-variance and highlight filtering, calibrated lighting, shadows, reflections, quality assets and motion review remain open. See [the static mesh format](../development/static-mesh.md), [material decision](../adr/0005-metallic-roughness-reference.md), [frontage decision](../adr/0011-mapped-frontage-reference.md), and [capability audit](render-capability-audit.md).

## Serial offscreen pass plan

The benchmark validates bounded scene, tone map and readback dependencies before encoding. The package-internal plan reports the first and last logical use of each resource in the command buffer. The benchmark binds dedicated Metal textures and a readback buffer with validated format, dimensions, access, storage and device identity. It retains those bindings through command completion. See [ADR 0034](../adr/0034-bounded-offscreen-pass-plan.md) for the boundary and tests.

Run `aegis-benchmark --offscreen-overlap-check` for the two-slot SDR and HDR ownership regression. It
gates the first GPU command so the test can check admission and readback while work is in flight, then
compares a reused slot against its original capture. See [ADR 0036](../adr/0036-offscreen-frame-ownership.md).

The native lab shares the scene and tone-map schedule. Run `aegis-demo --hdr-resolve` for the opt-in
linear HDR scene resolved to an SDR drawable. Each of the three submitted-frame slots may retain
one private HDR texture, with a logical limit of 64 MiB per slot. See [ADR 0038](../adr/0038-native-hdr-resolve.md).
