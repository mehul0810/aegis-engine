# Roadmap

| Gate | Outcome | Next evidence |
| --- | --- | --- |
| AI-compatible repository workflow | Coding agents work directly in a checkout from one canonical instruction source and an accurate, machine-readable capability registry. No gateway or required model service. | Verify the instruction shims, capability validator, and documented SwiftPM workflow; demonstrate a bounded agent task with exact build/test evidence before claiming broad tool compatibility. |
| Engine lab | Maintain a reproducible native renderer and a pinned game consumer. | Clean builds, visible Mac window and controls, deterministic route and offscreen readback. |
| Render and content foundation | Extend capability checks and allocation guardrails; build from the offscreen HDR and a bounded static mesh path to textured PBR material and asset tooling. | Same-frame image checks, motion and lighting review, repeatable GPU and allocation baselines. |
| First authored route | One original, polished street corner, walkable interior and convincing vehicle interaction. | Continuous play, readable feedback, camera clearance, and physical measurements on the tested Mac and OS before adding content. |
| Production vertical slice | Grow the first game milestone toward 0.25 km², six interiors, three missions and planned traffic/pedestrian counts only after validating the preceding route. The area is a game milestone, not an engine maximum. | Stable quality and lifecycle, input and coverage checks, and [measured performance on the declared device, OS and display](PERFORMANCE.md). Track M1 Max 4K/60 separately. |
| Larger world and hardware tiers | Let each game define world extent and streaming policy. Keep work bounded through per-asset, per-cell, active-set, residency and allocation budgets; choose a supported 30–120 FPS target based on measured hardware and display capabilities. | Compare multiple total world extents at a fixed active window, plus capability tiers on comparable play routes and quality budgets; validate any runtime adaptation and its transitions. |

## Current implementation state

Use the [current capability index](Documentation/development/capability-index.json) and
[qualification contract](Documentation/development/capability-qualification-v1.md).
Generate current maturity counts, family gaps and issue owners with
`python3 Scripts/qualification-report.py --roadmap --table`. A family can reference
multiple scoped records without qualifying the whole system. The [v2 snapshot](CAPABILITIES.json)
preserves the pre-migration evidence. Do not infer current support from it.

### Production execution order

1. Stabilize startup and shutdown, native failures, active reservations and recovery
   (#147, #13, #4). Keep one public lifecycle and require a failed start followed by
   retry, job drain and zero owners. Validate isolated native failure modes before increasing loads.
2. Reproduce the [regional measurement](Documentation/development/functional-qualification-2026-12-17.md)
   on matched revisions. Attribute CPU, GPU, memory and presentation costs separately
   (#5, #93, #127). Use those measurements to choose one bounded rendering or simulation change.
3. Exercise the public specification, asset cook, replay, diagnosis and relocated package
   through an independent project (#15, #90, #6, #91, #28). Extend the existing labs with independent
   work on anatomical definitions (#199) and durable actor state (#200).
4. Integrate independently reviewed motion, visual, spatial audio and living-world workloads.
   Require measured transitions across active and dormant tiers and compare multiple
   genres (#16, #185–188). Keep optional online and hardware paths out of baseline admission.
5. Qualify exact consumer and engine pairs (#184). Review legal and installation controls
   (#33, #180), the separate offline tool gate (#201) and sustained sessions per physical profile.
   Scope every decision to its measured workload and keep untested profiles open.

The immediate dependency order is: (1) runtime lifecycle and resource contracts; (2) render graph and generic scene submission; (3) reusable asset/material pipeline; (4) independently validated lighting and reflections; (5) queried hardware capabilities and adaptive profiles; (6) game-configured world streaming; and (7) rigging, physics, gameplay, and independent AI-agent production workflows. The first data-only scene-source contract is experimental and does not complete the asset or game workflow gates. These are engine workstreams, not ceilings on a consuming game's map size, genre, or content.

Core has an experimental immutable `RenderSceneSnapshot` plus a versioned, bounded, data-only `SceneDocument` that creates a static snapshot from JSON. `WorldPosition` now reaches generic multi-view snapshots and renderer submission; each view supplies its origin and maximum local offset. A game-owned synthetic consumer visits checkpoints across a virtual billion-segment extent while keeping at most three adjacent sector instances active and verifying their view-relative conversions. This is active-window integration evidence, not sector asset streaming. The disposable external candidate also maps its game-owned mesh ID to a local pack, loads it through `AegisAssets`, adapts it to AegisMetal's `SceneRenderMesh` input, and submits a selected view. A prior 2026-11-30 M1 Max candidate run completed a 320×180 frame with one draw and 1,485 geometry pixels; its exact checksum is recorded in [the consumer evidence](Documentation/development/scene-document.md). Bounded graph-owned color/depth target generations feed a separate native generic-scene lab route, share a current/peak heap-residency budget, copy output to the drawable, and report resize allocation timing. On 2026-11-30, release offscreen checks on an M1 Max compiled and rendered the configured two-view key-light path, passed same-frame image checks, matched direct and graph output exactly, and verified device-backed resize-generation accounting through command completion and retained-resource release. The native window's visible output and interactive resize still await visual inspection because the desktop is locked; this path remains experimental and is not a production renderer.

## Adaptive execution priorities

1. Tie actual frame delivery, resource pressure, and device capabilities to reproducible evidence ([#5](https://github.com/mehul0810/aegis-engine/issues/5), [#93](https://github.com/mehul0810/aegis-engine/issues/93), [#132](https://github.com/mehul0810/aegis-engine/issues/132)).
2. Qualify opt-in policy, owner-controlled residency, and render and simulation actuators ([#70](https://github.com/mehul0810/aegis-engine/issues/70), [#127](https://github.com/mehul0810/aegis-engine/issues/127), [#130](https://github.com/mehul0810/aegis-engine/issues/130), [#131](https://github.com/mehul0810/aegis-engine/issues/131)). Respond to measured bottlenecks: under memory pressure, defer optional loads or trim optional residency before lowering unrelated render quality. Preserve mandatory collision, gameplay events, and authoritative state.
3. Compare fixed and adaptive runs on the same pinned route. Verify bounded transitions, transient resource overlap, thermal or memory-pressure recovery, and a qualified fallback. Bind each result to its actual OS, GPU, display and workload. Test hardware-specific targets separately when making those claims.

The [interactive labs](Documentation/adr/0153-adaptive-host-cadence.md) now adjust frame requests using display and resource limits plus CPU, GPU and presentation feedback. Use the `current_device` capture profile for a fixed native baseline on the available Mac. Other configurations need their own evidence only when claimed. macOS 14 remains the deployment target. The default renderer stays in place until the optional Metal 4 path passes packaged consumer, physical and fallback checks.

## Pending production work

1. **Runtime and submission.** Measure representative resource residency and teardown using the registered-mesh benchmark's process and device counters, then extend the ordered pass and registered mesh contracts to cover streamed resources and game-controlled views. Explicit snapshots already pair rigid box and registered-mesh poses by game-owned lifetime ID. Offscreen registered-mesh GPU projections have a numerical reference. The motion probe rejects equal-depth ties and checks sampled prior actor and depth. The offscreen mixed output adds static projection, sampled face visibility, and a matched two-command HDR resolve. The native lab consumes the mixed HDR resolve through an explicit opt-in. The lab uses packed mixed history when its static face set fits. Exact ownership and production integration remain open.
2. **Assets and lighting.** Compile and inspect an original representative vehicle or building in a pinned native consumer. The image-driven specular proposal improves grazing accuracy but misses rotated smooth metal at lower sample budgets. The [filtered product method](Documentation/adr/0287-bilinear-specular-sampling.md) passed the held-out cases. [One preintegrated metal response](Documentation/adr/0288-planar-specular-response.md) now runs on the offscreen storefront. General runtime sampling and probe residency remain open. The opt-in native exposure path has stratified metering validated against full-image histograms. The opt-in directional path blends either nested or camera-depth maps. The static caster option is per map. Dynamic and mesh caster selection, production shadow acceptance, authored-light calibration, and production temporal history remain open. Issue #94 now supplies a footprint-matched reference that converges across four sampling densities for both synthetic reveal fixtures on M1 Max. The current MetalFX temporal candidate still fails the reveal quality gate in both views. The reference is valid for the tested fixtures. The independently pinned game's displayed route remains open for #10.
3. **Scale and frame delivery.** The offscreen streamed route now verifies eight crossing/reset cycles with logical and physical residency samples. The compiled storefront passes same-pose mesh and pending-retirement checks with two committed offscreen commands. Verify production asset residency and hitches during displayed traversal. Use representative visible captures to compare native and reconstructed output, then verify hardware tier and thermal transitions. The background and offscreen checks do not establish displayed cadence.
4. **Game SDK and agent verification.** Validate an original rigged actor in gameplay, extend reusable physics and gameplay systems, and demonstrate an independent agent building, testing, visually inspecting and packaging a separate pinned game.

## First-game integration exit test

An independent Monsoon Republic checkout must resolve its pinned engine and build without local path overrides. In its visible native window, a player must be able to roam its first authored district on foot and by car, choose a route without a scripted camera, enter and leave an authored interior, and complete and restart an objective. This game slice does not cap the extent of worlds other games can build. Verify world collision, camera, input and asset validation along that route. Record measured frame pacing, unified memory and thermal results for the declared hardware and OS before calling that profile's performance goal met. Passing the offscreen benchmark is necessary integration evidence, not this exit test.

See the [charter](Documentation/architecture/charter.md), [runtime plan](Documentation/architecture/runtime-plan.md), [renderer roadmap](Documentation/architecture/render-roadmap.md), [repository and stack standards](Documentation/development/repository-and-stack.md), and [first-game gate](Documentation/development/first-game-gate.md). No release date or finished feature is implied by the plan.
