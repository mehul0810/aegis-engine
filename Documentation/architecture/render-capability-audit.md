# Renderer capability audit

This audit maps the [renderer roadmap](render-roadmap.md) to the public engine. **Partial** means a narrower path exists, not that the milestone is production-ready. **Missing** means there is no implemented general capability corresponding to the milestone. Automated checks are linked where they exist; passing a synthetic offscreen check is not a visible, representative game validation.

| Roadmap item | Status | Evidence and remaining boundary |
| --- | --- | --- |
| REN-001 device and queues | Partial | [StreetRenderer](../../Sources/Render/StreetRenderer.swift) creates the Metal device and command queue; broader capability selection remains open. |
| REN-002 drawable and presentation | Partial | [NativeStreetApp](../../Sources/Platform/NativeStreetApp.swift), [presentation recorder](../../Sources/Platform/PresentationIntervals.swift) and [tests](../../Tests/Rendering/PresentationIntervalsTests.swift); no representative sustained 4K interactive result. |
| REN-003 resource lifecycle | Partial | [RenderCapacity](../../Sources/Render/RenderCapacity.swift) bounds offscreen allocations and renderer submission is bounded. General residency, streaming and lifetime management remain open. |
| REN-004 render graph | Missing | No general graph or automatic resource lifetime scheduling. |
| REN-005 shader and pipeline management | Partial | [StreetRenderer](../../Sources/Render/StreetRenderer.swift) compiles bundled source and creates pipelines; general precompilation and persistent caching remain open. |
| REN-006 camera and projection | Partial | [FollowCamera](../../Sources/Core/FollowCamera.swift), [opt-in continuity](../../Sources/Core/CameraContinuity.swift) and [tests](../../Tests/Rendering/StreetCameraSessionTests.swift); broader camera tools and production acceptance remain open. |
| REN-007 HDR | Partial | [ToneMapPass](../../Sources/Render/ToneMapPass.swift) and [material reference](../../Benchmarks/GPU/MaterialReference.swift) cover a linear offscreen buffer and SDR resolve. HDR display output, calibrated exposure and interactive acceptance remain open. |
| REN-008 PBR materials | Partial | [SceneMesh](../../Sources/Core/SceneMesh.swift), [static-mesh decoder](../../Sources/Assets/StaticMeshPack.swift), [mip generation](../../Sources/Render/MaterialMipChain.swift), [Metal shader](../../Shaders/Geometry/Street.metal), [input tests](../../Tests/Security/StaticMeshPackTests.swift) and [pixel checks](../../Benchmarks/GPU/MaterialReference.swift). A single decorative mesh has bounded color, metallic–roughness and normal maps with basic mip filtering; three instanced groups have scalar overrides and [one selected exterior frontage](../../Sources/Render/StreetFrontageMaterial.swift) supports two bounded maps on a solid shell or a room's street-facing walls and lintel, with [solid](../../Benchmarks/GPU/FrontageReference.swift) and [doorway](../../Benchmarks/GPU/RoomFrontageReference.swift) synthetic Metal controls. The [normal minification diagnostic](../adr/0005-metallic-roughness-reference.md#normal-minification-diagnostic) reproduces a false specular highlight from averaging normals before shading. An opt-in [discrete normal-distribution reference](../adr/0020-normal-distribution-filter.md) handles at most four authored directions and improves the synthetic minification and motion controls. General variance-aware filtering, broader assets and lighting remain open. |
| REN-009 deferred or hybrid lighting | Missing | The lab uses a forward reference path. |
| REN-010 directional and local lights | Partial | The shader has one directional light and an optional bounded, unshadowed [point light](../../Sources/Core/ScenePointLight.swift); calibrated units and general light management are absent. |
| REN-011 cascaded shadows | Partial | [One opt-in fixed directional map](../../Sources/Render/StreetDirectionalShadow.swift) offers hard and bounded filtered sun shadows, with [synthetic Metal checks](../../Benchmarks/GPU/ShadowReference.swift). Cascades, broader filtering and production validation are missing. |
| REN-012 image-based lighting | Partial | [Analytic two-color environment](../../Sources/Render/StreetEnvironment.swift) is retained. The opt-in [diffuse image probe](../../Sources/Render/StreetDiffuseEnvironmentProbe.swift) projects a bounded equirectangular linear-RGB map into nine cosine-convolved SH coefficients for the existing PBR mesh, selected mapped frontage and instanced material paths. CPU sphere-integral tests, native-host Metal readbacks and an M1 Max offscreen shader comparison check it. The offscreen [HDR-probe evaluation](../../Benchmarks/GPU/ProbeReference.swift) and [prefilter report](../adr/0018-prefiltered-probe-evaluation.md) remain informative. Split-sum specular failed directional quality controls. Directional sampling passed a single-lobe synthetic quality gate at a high cost. Specular image lighting, probe import and residency, local probe blending, parallax and production-scene acceptance remain open. See [the diffuse probe decision](../adr/0021-diffuse-image-probe.md). |
| REN-013 GPU culling | Partial foundation | [Opt-in CPU frustum reference](../../Sources/Render/StreetFrustum.swift) skips bounded static street instances only; [Metal comparisons](../../Benchmarks/GPU/VisibilityReference.swift) preserve offscreen shadow casters. General GPU frustum and occlusion culling remain missing. |
| REN-014 instancing | Partial | [StreetRenderer](../../Sources/Render/StreetRenderer.swift) batches fixed procedural geometry; [instanced reference](../../Benchmarks/GPU/InstancedReference.swift) tests material grouping. General scene batching remains open. |
| REN-015 hierarchical LOD | Missing | No general LOD hierarchy. |
| REN-016 motion vectors and history | Partial foundation | [Serial static-motion diagnostic](../../Sources/Render/StreetMotionDiagnostic.swift) optionally checks prior depth and static face identity with strict or conservative subpixel sampling; [Metal checks](../../Benchmarks/GPU/HistoryReference.swift) cover disocclusion and mismatches. Separate [analytic-plane](../../Benchmarks/GPU/JitterReference.swift), [street-renderer](../../Benchmarks/GPU/StreetTemporalReference.swift) and [fixed-car rigid motion](../../Benchmarks/GPU/RigidMotionReference.swift) experiments are offscreen references only. General actor identity and motion, certified temporal color history and production reconstruction remain missing. |
| REN-017 MetalFX | Partial research | An [offscreen benchmark-only pilot](../../Benchmarks/GPU/MetalFXPilot.swift) encodes a synthetic street and one fixed car; [the decision](../adr/0016-metalfx-offscreen-pilot.md) records mask, quality and history limitations. The renderer and native host do not integrate MetalFX. |
| REN-018 dynamic resolution | Missing | No runtime resolution controller or reconstruction. |
| REN-019 GI probes | Missing | No global-illumination probes. |
| REN-020 SSAO | Missing | No screen-space ambient occlusion. |
| REN-021 SSR | Missing | No screen-space reflections. |
| REN-022 reflection probe blending | Missing | No reflection-probe system. |
| REN-023 contact shadows | Missing | No contact-shadow pass. |
| REN-024 skin scattering | Missing | No skin shading model. |
| REN-025 hair and vegetation | Missing | No dedicated hair or vegetation renderer. |
| REN-026 layered automotive materials | Missing | Scalar metalness on one fixed group is not layered automotive shading. |
| REN-027 volumetric fog | Missing | No volumetric fog. |
| REN-028 atmospheric scattering | Missing | No atmospheric scattering. |
| REN-029 water | Missing | No water renderer. |
| REN-030 GPU particles | Missing | No GPU particle system. |
| REN-031 motion blur and depth of field | Missing | No motion-blur or depth-of-field pass. |
| REN-032 graded exposure | Missing | The fixed reference tone map is not graded, adaptive exposure. |
| REN-033 virtual geometry | Missing | No virtual geometry system. |
| REN-034 virtual textures | Missing | No virtual texture system. |
| REN-035 advanced dynamic GI | Missing | No dynamic global illumination system. |
| REN-036 hardware ray tracing | Missing | No hardware ray-tracing path. |
| REN-037 hair strands | Missing | No strand renderer. |
| REN-038 neural rendering | Missing | No neural-rendering path. |

The next material acceptance work is reusable material handles, multi-material meshes, a bounded production asset compiler, specular environment lighting, repeatable authored visual references and measured lighting/shadow increments. The first hardware gate remains a representative, visible 4K-output route at 60 FPS on M1 Max with 32 GB; no such result is established by the synthetic checks here. Hardware-aware 30–120 FPS selection is also a goal, not an implemented adaptive policy.
