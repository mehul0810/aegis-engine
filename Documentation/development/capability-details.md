# Capability implementation details

Use the exact supported scope, evidence, exclusions and revisions in the [registry](../../CAPABILITIES.json) for qualification. The implementation notes below also cover experimental paths.

## bounded_checkpoint_store

The offscreen snapshot route reconstructs two outbound inspection frames across fresh processes and falls back after a truncated newest generation. A serialized owner can publish two checksummed save generations. The native sector sample restores player position, objective and resident sector IDs and migrates a legacy payload.

Private single-writer directory, 64 KiB payload. Process interruption only. No power-loss, concurrent writer, arbitrary entity or independent game guarantee.

## engine_lifecycle

The native snapshot route supports monitored offscreen restart cycles and exercises rollback and repeat sessions with a held job and host-managed frame drain. EngineRuntime provides session ownership for fixed-step policy, bounded references, a dependency-ordered subsystem graph, and an optional owned job executor. The street and generic snapshot hosts close frame admission and wait for committed Metal commands and runtime jobs before releasing resources. The generic host can hold the renderer and submitted frames against a shared residency budget through retirement.

Subsystem hooks remain synchronous on the lifecycle caller's executor; hooks must not reenter lifecycle methods. Timed drain reports unfinished jobs and retains owners. Bounded startup and GPU probe failure records do not establish crash containment. Synthetic startup, retirement, and repeated-session tests pass on the tested revision. Copy-on-write sector-state staging has not been benchmarked against a representative streaming workload; the visible street lifecycle test covers twelve paced sessions over three minutes on M1 Max. Long-duration game stability remains open.

## resource_accounting_and_residency

Level 3 scope only. Logical accounting for four caller-selected mip chains and a separate 25-sector window using declared byte costs.

Stream charges cover declared payloads only. Unbudgeted loader scratch, external copies, untracked GPU work and other renderer allocations need separate accounting. The host supplies fresh pressure decisions and identifies optional work. A device monitor can sample process and Metal counters. Each owner must apply its share of a decision only once. System pressure is unknown until the first event. Actual OS pressure delivery, recovery under system load and game-level GPU degradation remain unverified. Caller estimates do not measure allocations; OS process footprint and Metal device allocation remain aggregate readings that may overlap on unified memory and are never summed. Manual preview remains experimental and has no pinned standalone consumer yet; its receipt starts at the preview request, excludes cooking completed earlier, and does not establish cook-to-visible latency or physical residency. The logical overlap cap excludes decode allocations and driver overhead, and staging/upload is synchronous. Complete charge/release integration and physical-device high-water/recovery traces remain open. Existing target counters only cover heaps sharing that budget.

## job_system

The native route runs sector decode and fixed-tick motion through an owned bounded queue with cancellation, contention and drain checks. Core has an experimental asynchronous job executor with a hardware-capped worker budget, bounded pending queue, oldest-ready scheduling, per-job QoS, indexed same-system dependencies, cancellation, queue-wait metrics, optional execution timing, and bounded drain diagnostics. EngineRuntime can own and gate it; WorldSectorStream can submit through that runtime.

Cancellation is cooperative for running operations; timed drain reports unfinished work and does not release runtime resources. The executor has no work-stealing or per-core placement, and elapsed operation time includes suspension. It does not measure CPU utilization or system pressure. Matched synthetic M1 Max backlog measurements cover one producer. Representative throughput, multi-producer contention and physical-host lifecycle evidence remain open.

## entity_component_system

A persistent route entity supplies speed, position and render identity across two cell transitions. EntitySimulation exposes a bounded, single-owner store with generation-checked handles, absolute poses, cell membership and activation. Fixed ticks query selected cells in caller order, sort by slot, rebase local positions and validate mutations before committing. Consumer-owned typed columns support live component lookup and indexed two-column joins in active tick order. Games can map persistent IDs to live handles and run pure joined snapshot transforms serially or on bounded jobs. The interaction lab transfers a simulated body across cells. NPCDecision scores sight and hearing memories and routes toward reachable goals on one bounded grid with resumable searches. NPCLocalAvoidance selects bounded velocities for caller-supplied moving discs. An opt-in release test compares position layouts with explicit scratch allocation counts and bytes.

Each store allows up to 10,000 registered entities. Games choose cell boundaries, clocks and inter-store identities. Candidate work includes dormant members of selected cells. Columns retain stale values until slot overwrite or teardown. Indexes retain one tick snapshot and read live values. Handles are transient. Games serialize IDs and own write conflicts and transactions across systems.

## core_math

WorldPosition stores finite Double coordinates. Sector windows and render snapshots convert them to local Float coordinates within a caller-selected range. Snapshot poses interpolate in world space before per-view conversion. The native snapshot route crosses in both directions at a 1e12 m base, rejects two invalid origins and checks entity identity, floor hits within 1 mm and exact unshifted reference pixels. Two 32-tick sessions passed offscreen.

The street simulation still uses local coordinates. Independent game continuity and general spatial queries remain open. Positive drawable timestamps on the live diagnostic remain unverified.

## static_mesh_and_material_pack

Five opaque material families derive from validated pack fields and select at most ten pipelines per snapshot renderer. Bounded static mesh JSON, binary asset formats and a game-owned scene mesh catalog provide experimental asset loading. The V6–V8 compiler retains finite per-material glTF normal strength, core emissive factors, and the scalar KHR_materials_clearcoat factors through versioned packs and both runtime renderers. Zero-clearcoat output retains earlier versions; V8 is selected when nonzero coat data needs storage. A versioned, hash-checked offline manifest compiles original synthetic glTF fixtures through the existing importer, including Blender-authored UV/material data and deterministic per-mesh material deduplication with stable submesh mapping. The manifest CLI can reuse packs from a digest-pinned prior build when embedded inputs, driver, compiler and host identity match. StaticCutoutPass renders opt-in unlit cutouts with forward depth and nearest mip sampling. BlockTextureUpload admits caller-cooked BC1, BC4 and BC5 levels with an RGBA8 baseline on unified memory.

AssetFileStore verifies indexed files and raw or LZFSE archive ranges. Timed requests cancel queued work but cannot interrupt synchronous filesystem calls. These bootstrap formats and synchronous catalog are not a stable SDK, a general registry or streaming/residency manager. The Blender path covers one synthetic static export via embedded glTF 2.0 JSON; .blend and GLB are not manifest inputs, and vertex COLOR_0 remains unsupported. Only scalar clearcoatFactor and clearcoatRoughnessFactor from KHR_materials_clearcoat are supported; clearcoatTexture, clearcoatRoughnessTexture and clearcoatNormalTexture are unsupported, as are emissive textures and indirect light transport from emissive surfaces. Equivalent cooked materials deduplicate only within one mesh; the V8 JSON pack has no shared texture table. LOD and mip generation, cross-asset material sharing, rights-cleared vehicle art, pinned-consumer qualification and physical upload measurements remain open. Logical payload accounting excludes temporary decoding and physical memory.

## offline_static_gltf_compiler

Level 3 scope only. Release CLI compilation of two pinned opaque embedded glTF variants into V6 JSON packs with one material and range on one Mac.

Clearcoat maps and all other glTF extensions remain unsupported. No general glTF support, external resources, generated mapped tangents, arbitrary normal conventions, vertex COLOR_0, transparent materials, animation, skinning, full scene graph, cross-asset material/texture sharing, texture streaming or general Blender/.blend import. Confirm exact command and output formats against the integrated compiler.

## pbr_materials_and_hdr

The lab has bounded metallic-roughness and normal-map paths including finite per-material glTF normal strength, an opt-in scalar clearcoat GGX top layer across Street and snapshot renderers, selected instanced material groups, linear offscreen HDR, and an SDR tone-map resolve.

PBR Neutral and manual exposure are available on the opt-in linear HDR to SDR path. Clearcoat maps are unsupported; the two-color environment is an approximation and the diffuse probe has no coat specular response. Arbitrary-HDR runtime specular lighting, vehicle reference comparisons and physical budgets remain unqualified. A bounded stratified GPU meter drives the rate-limited controller in the opt-in native lab. Offscreen checks compare it to a full-image median at four render sizes. Game-level calibration, HDR display output, general material management, and representative art acceptance remain open.

## directional_shadows

A native offscreen projection compares receiver masks for one rigid box proxy at five camera depths against a fixed map. The opt-in directional path supports one fixed or texel-snapped map and two texel-snapped maps with either nested coverage or camera-depth fitting and blended selection.

The camera-depth path uses two game-configured ranges and fixed caster padding. An independent opt-in culls static instances against each light clip volume. Mesh and dynamic caster selection, automatic distance selection and production-scene acceptance remain open.

## diffuse_image_based_lighting

The sample blends two authored skies at nine weights in a controlled PBR projection and checks translated-view parity offscreen. An opt-in bounded equirectangular probe is reduced to nine diffuse spherical-harmonic coefficients for selected material paths. The coefficients can be rotated around world Y without resampling. A caller can sample a connected local lattice of up to 16 probes per axis and bind one interpolated result to the existing street renderer.

The local lab checks one receiver per update. The caller separates connected regions. There is no per-pixel volume lookup, wall visibility solver, automatic residency, or production environment validation.

## temporal_reconstruction_and_metalfx

Level 3 scope only. MetalFX on a nine-frame lateral jitter path at 1024 by 576 with cut reset, spatial comparison and native recovery.

The generic sample API does not rasterize a skinned motion buffer. The mixed temporal benchmarks verify GPU color against a CPU reference and report offscreen cost. The native temporal lab restarts jitter when its predecessor has not completed successfully and remains limited to the explicit rigid sample path. The mixed MetalFX reveal quality gate was rejected on both synthetic fixtures. The Metal 4 spatial pass is not yet wired into the main renderer or native presentation path. Production history and interactive MetalFX remain open.

## generic_world_streaming

The lane test re-admits the original payload as a third generation and checks restored pixels and navigation. The native offscreen route switches two bundled lane generations in both directions after checking failed decode and retry. A Core window reconciles game-selected sectors with explicit floating-origin conversion. Paired offscreen checks measure small mesh admission and frame costs. Manifests can check reciprocal seam IDs and a shared positive-area boundary face. An opt-in asynchronous actor reserves pending and resident payloads against local limits and an optional shared ledger, discards obsolete results and supports explicit retries. A pressure-aware update can defer, cancel and evict caller-designated optional sector generations within policy limits. The versioned in-memory sector manifest tags renderer, collision and walkability values as one complete generation, declares bounded reciprocal seams, and lets callers stage replacements under the same budget. Synchronous queue saturation defers unscheduled requests without holding staging leases. A later update or load retirement retries in caller order. Loader errors and rejected memory admissions still require an explicit retry.

Discovery, payload loading, and cost estimates are game-owned. The native sample includes an opt-in async route with held boundary and reset behavior. Headless controls verify both seam directions and delayed reset. The offscreen benchmark verifies individual sector mesh admission and eviction on one queue with a pending command, same-pose parity, and changed pixels in the newly loaded sector. The default async route shares one preuploaded mesh. An opt-in streamed route decodes bundled sector mesh packs on demand, validates their reservations, and uploads or evicts their GPU handles before changing the view. An eight-cycle offscreen report checks forward and reverse crossings, peak logical residency and byte-identical resets. The same report verifies a compiled storefront at the goal, tests its eviction with two submitted commands, and records physical footprint, Metal allocation and CPU update time by mutation. The candidate consumer compares culled Metal readbacks from two distant active windows against full submission. The package-only activation owner binds one generation and origin per tick. A synthetic offscreen fixture checks Metal readback, Jolt sweep, tile route and pending-frame retention across a failed activation and retry. The native streamed sample stages one handle, lane interval and reference tile for the current sector. The scene session validates installed handles before committing all three. A separate native-session fixture exercises a Jolt sweep, tile query and Metal readbacks across rejection and retry. The sample uses fixed bundled content and has no general collision or navigation loader. Generic stream/window APIs preserve permissive validators for compatibility, so manifest consumers must use the validated factory or supply the matcher. Native traversal, physical residency and GPU upload hitches remain open.

## large_world_position_math

Level 3 scope only. 25 sectors west east west at zero and 1e12 metres, exact corner offsets and payload identity. The room restores a distant entity once under a changed origin. WorldPosition stores finite absolute metres in Double precision and converts to caller-budgeted local Float coordinates. The street sector window and generic scene snapshots have separate game-selected origin paths.

Finite floating-point precision applies at extreme coordinates. Simulation and generic-scene sector continuity, physical residency and representative traversal remain open.

## queued_hdr_lighting_lookup

The lookup and deformation passes share bounded same-queue compute admission. The room relights a crop using a same-command lookup and verifies denied update retention. AegisMetal updates a reusable bounded RGBA16Float lookup texture with a trusted consumer compute kernel and finite float4 parameters.

The caller encodes and reads on one retaining command from the owning queue. The pass exposes no historical texture versions, cross-queue synchronization, lighting model or projection policy. Logical bytes exclude driver alignment.

## rectangular_opening_diffuse_visibility

The room scales lighting using a doorway integral checked against quadrature. Core computes normalized diffuse visibility of a double-sided rectangular opening, clipping its visible polygon at the receiver horizon before spherical edge integration.

This CPU geometry reference excludes scene blockers, material transport and interreflection. The caller supplies finite orthogonal axes and a unit receiving normal; invalid or coplanar queries return zero.

## production_physics

Level 3 scope only. Single box-floor physics scene with a pushable crate and box walker proxy, 150 push ticks, 180 rest ticks and reset.

Callers serialize whole ticks. Scratch snapshots report reservations, peaks and local denials, excluding RSS. Eight 16 MiB scratch slots cover worlds and optional overflow stacks, excluding other allocations. Exhausting the final stack can terminate the process. Dense contact failure and global factory coexistence remain unresolved. Up to 16 virtual characters use world-Y gravity. Character and joint worlds cannot be cloned. Vehicles sample stationary and kinematic roads. Visual blending, one-axis compliance and authored fragments do not provide active animation drives or general deformable bodies. Point traces exclude virtual characters and approximate curved flight. Vehicle handling, optional work estimates, pool latency and production routes remain unqualified.

## platform_capability_detection

The room uses device events with an injected direct-render fallback. The native hardware report queries GPU capabilities, memory, active logical CPUs, OS, thermal state and display. The adaptive report separates OS API availability, device support and starting cadence limits.

These are point-in-time facts. A Metal 4 queue needs a separate bound diagnostic. The report does not establish delivered FPS, storage performance or a qualified rendering path.

## render_graph_and_resource_lifetimes

The street paths retain their bounded pass plans. The generic scene target set uses a validated RenderGraphPassSchedule for opaque color/depth work followed by a same-format presentation transfer on the renderer's private command buffer; immutable target generations remain retained through Metal completion. The snapshot route resolves into a separately charged output before postprocessing. It checks direct parity, denied resize recovery, overlap and retirement across 640×360 and 512×288. Two 32-tick sessions passed offscreen.

The generic schedule supports one color and depth attachment and a same-format copy to a caller-owned destination. Scheduled attachments must remain unchanged between opaque and resolve. Estimates exclude driver overhead and physical traffic. There is no transient aliasing, general pool or cross-queue synchronization. Positive drawable timestamps on the live diagnostic remain unverified.

## generic_scene_render_snapshots

Level 3 scope only. Four vehicle cameras, submitted old floor frame matches direct pixels exactly, replacement changes at least 100 pixels per view. The native route checks game-owned snapshots, camera cuts and immutable mesh replacement while an older frame is held. The street renderer accepts explicit box and registered mesh snapshots; a separate Core snapshot and renderer supports bounded multi-view state, layers, game-owned IDs, view-relative positions, opaque mesh submissions, opt-in conservative per-view CPU frustum culling, and screen-space selection among game-authored mesh LODs. Per-view inputs can add bounded point and spot lights, distance haze and wetness. Metallic-roughness surfaces can opt into water highlights and distant haze reflections. An independent opt-in pass supplies an authored sky gradient and sun disc. PlanarSurfaceMark computes clipped moving paint rectangles on flat receivers. The environment benchmark records paired command timing and image controls.

The paths have different scene and ownership contracts. SceneSnapshotRenderer.beginFrame() creates a private command buffer and returns a required SceneSnapshotFrame: the raw buffer is not exposed; abandoned frames return per-view transform slots and graph target generations immediately, and submitted frames retain them until Metal completion. This renderer-owned frame API replaces the caller-owned encode(..., command:) overloads, so those callers must migrate. The three-slot pool limits encoded views held by one command. Generic camera culling is disabled by default. Direct and scheduled passes can use a static CPU index for matching instance sets. Generic LOD remains a flat per-mesh policy. The generic snapshot renderer uses versioned material-mip policy V1 for full mip chains, sampler behavior, and logical RGBA8 byte accounting. Dynamic hierarchy updates, occlusion, GPU visibility/LOD, level generation, transitions, residency, unload/streaming, clustered lighting and local shadows remain open. Tests cover abandonment, submitted multi-view retirement, cleanup waiting, and material mip parity; hosted Metal verification is tied to the tested revision. Native visual acceptance and representative game-scene quality and performance remain open.

## material_registry_and_multi_material_assets

Manual mesh preview checks the staged table revision. The offscreen fixture counts encoded color draws and pipeline changes and verifies allocation refusal and cancellation. The asset benchmark reports first draw and repeated camera passes with a bounded pipeline inventory. The sample replaces a panel under a held frame while checking retained frame and unchanged companion output. Its explicit street projection shares the trim texture upload. Static mesh packs carry bounded mesh-local material handles, selected mapped material data and finite per-material normal strength. Callers can budget the renderer table before upload, and the asset report exposes both the budget and the charge. MaterialTextureBindings optionally binds 16 read-only color textures via a Tier 2 fragment argument buffer with a direct fallback.

Registered mesh textures can share identical renderer-local uploads. An independent opt-in reuses exact registered material pipelines within one renderer. A physical Metal test verifies in-flight draws across replacement of a whole renderer with a table that reuses a handle. There is no general reusable material registry, stable cross-asset handles, full extension support, or authoring/runtime lifecycle contract.

## production_asset_pipeline

Level 3 scope only. Two authored single-material assets from factory Blender 5.3.0 exports to embedded glTF and V6 packs on one Mac.

The importer is not general glTF; the Blender path accepts only its embedded glTF JSON output, and the fixture does not qualify a general artist workflow. Finite glTF normalTexture.scale values and bounded core emissiveFactor values are stored as material data and applied at runtime; unsupported textures/extensions, values outside the documented ranges and out-of-Float-range normal strengths remain unsupported. Emission does not light other surfaces. Vertex COLOR_0, compression, LOD, animation, shared cross-file material lifecycle, representative art and production content pipelines remain open. Synthetic readback verifies normal strength and emissive factors change rendered pixels, but does not establish representative visual quality, indirect light transport or isolated cost.

## specular_image_lighting_and_reflections

Level 3 scope only. Planar wet road reflected view at 512 by 288 and bounded versus full captures at 784 by 512, including camera turns.

The lower-budget image estimator misses a smooth-metal case. Both arbitrary-HDR MIS candidates miss the frozen 48-case synthetic gate at 1,024 samples per proposal. The optional M1 Max Metal profile includes the Owen-scrambled candidate and measures only BRDF evaluation with CPU-precomputed directions/PDFs, not GPU proposal generation or a full renderer workload. The analytic MIS path has high isolated 4K cost. The planar view supplies transforms. Consumers own scene submission, clipping, targets and material sampling. Integrated specular IBL, probe blending and residency, SSR and ray tracing remain open.

## gpu_visibility_and_lod

Level 3 scope only. Full-detail GPU indirect culling versus direct draws. Separate distance reduction of whole thin fittings in a fixed offscreen survey.

Reusing an unchanged instance array avoids rebuilding the index. Equal arrays with distinct storage may require a full comparison. Motion, a different interpolation fraction or rebasing falls back to the scan. No general GPU visibility pipeline, occlusion, automatic LOD generation or production workload qualification. Shadow selection remains independent.

## rigid_motion_vectors

Level 3 scope only. Fixed-camera opaque rigid vehicle motion over four offscreen frames at 1024 by 576. Count absolute horizontal velocity above one input pixel.

Only the short CPU history strip feeds the snapshot output. The registered-mesh GPU diagnostic is separate and offscreen. General disocclusion, full-screen integration, skinned vectors and production reconstruction quality remain open. Positive drawable timestamps on the live diagnostic remain unverified. The independent motion test is offscreen only.

## ai_programmatic_game_workflow

Repository instructions support direct coding-agent work with shell, SwiftPM and Git. A pinned scene sample and candidate fixture demonstrate bounded programmatic consumer paths. The headless scene tool validates static instance edits and undo with catalog material variants. The macOS recipe generator uses that CLI to populate a standalone SwiftPM package with exact engine and physics pins. A validated scene marker changes a headless driving objective and its arrival tick. The regression checks reproducibility, refusal to overwrite and recovery from corrupted content.

Only one engine-owned driving example and one integer objective are supported. It requires a trusted checkout and scene tool. Visible play, arbitrary game generation, distribution and independent-agent production qualification remain open.

## hardware_adaptive_quality

Level 3 scope only. Two 22-frame offscreen surveys reduce 3840 by 2160 input to 1920 by 1080 with spatial scaling and constrained detail under load. Injected rejection restores native immediately and on resize.

Cadence controls scheduling only. Existing host entry points and recordings stay fixed. The advisor does not apply image settings. Visible transitions, sustained frame delivery, production profile selection and representative game measurements remain open.

## environment_simulation

The optional room replay drives daylight, a water plane, a reed, offline rain sound and vehicle drag from the same weather clock. An optional lab capture compares three surface and haze states. Core can sample a single version 1 environment transition at caller-supplied simulation time. The fixture covers time of day, horizontal wind, rain intensity and surface wetness. A separate per-camera state can derive temporal haze, a rain signal and surface wetness.

The room uses synthetic checkpoints, a single reed and an offline noise mix. Continuous visual transitions in an authored interior and cross-device parity remain unverified.

## snapshot_working_set

Level 3 scope only. Four 1280x720 vehicle views, one target heap generation, exact scheduled and direct output and zero residual target bytes. The native sample checks shared-ledger denial at valid sizes, preserves offscreen pixels and retries through a held submission before draining. The generic macOS host accepts explicit renderer and target limits. Callers can share one Core ledger across the renderer, in-flight frames and overlapping target generations. After submissions drain, an opt-in host can retry once without overlapping target generations when the new heap fits alone.

Retained textures and other owners keep their charges. A failed retry can leave no current target if the previous extent cannot be restored. Driver overhead, physical pressure and visible resize recovery still need measurement.

## heightfield_tiles

A separate orthographic strip experiment compares normal, parallax and displaced surface queries without changing tile geometry. The native offscreen lane checks one east 2:1 edge in both directions against emitted triangles and collision along its center. A bounded halo grid produces an indexed terrain mesh with smooth vertex normals and local height and face-normal queries on the same triangles. One edge can join a full aligned 2:1 neighbor. The rendered edge and surface queries share the same transition triangles.

The game supplies shared samples and chooses LOD, neighbors, streaming and physics integration. Multiple transitioned edges, mixed corners and arbitrary ratios are unsupported.

## snapshot_local_lights

Level 3 scope only. Four 1280x720 vehicle camera cuts with directional baseline, point and spot changing >=100 pixels each, 32 ordered lights, rebase changing <=1 percent of pixels. The native interior checks 32 selected emitters, point and spot controls and exact offscreen parity across a camera cut and origin change. Generic scene snapshots select up to 32 unshadowed point and spot lights per view from 256 candidates. Metal evaluates the selected lights in view-relative coordinates. Optional camera culling rejects range spheres outside the interpolated view before packing.

Layer selection rejects overflow. The shader evaluates each submitted emitter per fragment. Dense-scene cost, clustered culling, local shadows and authored interior quality remain open.

## snapshot_atmosphere

A separate opt-in compute pass integrates a homogeneous box along supplied rays with one thin pane. The room replays enclosed and outdoor rain offscreen while environment presentation remains pending. Weather transitions and caller-provided daylight and exposure drive per-view distance haze and wet surface shading. Optional camera state smooths exposure, integrates wetting and drying separately, suppresses enclosed rain immediately and resets history on cuts.

One homogeneous setting applies to the entire view. The caller supplies enclosure and exposure. The rain signal does not render particles. Sky scattering and visual acceptance remain open.

## native_snapshot_input

The generic snapshot host optionally collects keyboard and extended gamepad transitions for game-owned action bindings. The queue collapses adjacent identical axis readings. The interaction lab consumes taps, remaps its launch controls and pauses on focus loss or disconnect.

Up to four extended controllers and 256 queued events per drain. Overflow discards the partial batch and resets held state. The host temporarily owns element handlers. Synthetic replay and AppKit event injection do not verify physical controllers, reconnect behavior, sleep recovery or end-to-end latency.

## native_snapshot_overlay

DialoguePlayback supplies branching caption timing, interrupted cursors and validated choice references to game-owned overlays. The opt-in AppKit snapshot overlay supports bounded HUD and menu text, named buttons, selection restoration, paging and high contrast. The interaction lab supplies pause, settings, control hints, remapping presets and timed crossing captions.

The menu stack supports eight levels with twelve rows per page and text scaling up to 150%. Captions, bindings and persistence are game-owned. AppKit output is separate from Metal capture. Offscreen checks do not establish visible native presentation, physical input latency or production accessibility.

## skeletal_skinning_and_character_animation

The separate rig check can pause one take and export one 640 by 360 sRGB PNG from an independent camera. The snapshot sample binds lab geometry to a route-owned hierarchy and bakes nine Metal poses checked against CPU skinning. An opt-in native scene can draw a game-supplied rig through Metal skinning and use a game-owned pose update.

The bounded rig pack and headless Blender exporter cover one linear rig and sampled timeline. General character import, clip blending, facial animation, and production validation remain open.

## production_interactive_4k60_m1_max

The experimental native-resolution control renders two 32-tick sessions at 3840×2160 offscreen, checks scheduled output against direct and replay hashes, and measures serial timings, separate sampled memory peaks and thermal states. The physical capture reporter can reject an ineligible hardware report before starting a capture.

The measured panel is 3456×2234. This lab has zero presented 4K frames. An eligible display, representative interactive route, frozen thresholds, three warmed captures with joined fresh frames, pacing, thermal, memory and resolution evidence and image review are still required.

## qualified_technique_discovery_contract

A session-local room registry selects scheduled or direct rendering with matched readback. A bounded, versioned Core registry contract validates technique requirements and chooses only qualified paths or explicitly opted-in experiments, returning a machine-readable reason with engine, workload, and hardware-scope provenance.

The contract does not provide production technique entries, drive default renderer or residency decisions, or establish physical hardware qualification. The existing hardware adapter queries native facts; callers must supply current resource, revision, workload, and matching hardware-scope evidence.
