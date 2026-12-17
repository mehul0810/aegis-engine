# Preservation branch evidence and remaining work

These notes retain the detailed follow-ups from the implementation roadmap. The registry lists the current gates and dependencies.

## core_runtime_and_resource_contracts

### nextGate

Preservation-branch evidence and remaining work: Add dependency-ordered system startup and rollback when a second real subsystem consumes the contract; record phase-level setup/shutdown cost and verify repeated native init/shutdown resource return on physical Apple Silicon before promoting lifecycle maturity.

### technicalDebt

Preservation-branch evidence and remaining work: The runtime owns the fixed-step policy and registered object references, but AppKit window setup remains in the sample and no general dependency ordering or partial-start rollback exists.

### securityRisks

Preservation-branch evidence and remaining work: The registry bounds reference count, not bytes, and registration occurs after construction; future allocation paths need pre-allocation byte budgets and predictable partial-start cleanup.

### performanceBottlenecks

Preservation-branch evidence and remaining work: No baseline separates setup, simulation, submission, and teardown cost for a shared lifecycle.

### hardwareValidationGaps

Preservation-branch evidence and remaining work: No repeated init/shutdown leak or memory-pressure profile on physical Apple Silicon.

## render_graph_and_scene_submission

### nextGate

Preservation-branch evidence and remaining work: In an unlocked native M1 Max session, inspect the generic-scene sample and resize its drawable while commands are in flight; compare the logged aggregate heap high-water with the shared budget and record allocation hitches. Then capture a representative material route at close and grazing views and measure 4K/thermal behavior before adding graph read dependencies or promoting the renderer.

### technicalDebt

Preservation-branch evidence and remaining work: StreetRenderer still owns the fixed lab pass sequence. SceneSnapshotRenderer has an immutable resolved mesh table and no generation-aware asset registry, streaming/unload policy, GPU culling/LOD, general graph execution, or sampleable graph output.

### securityRisks

Preservation-branch evidence and remaining work: Snapshot, mesh, texture-object, draw-call, renderer logical-byte, per-target-generation, and shared target-heap budgets reject over-budget allocations; device-reported heap size is reconciled before texture creation. Texture, pass-descriptor, and heap-object retention keeps the reservation alive. Transient driver allocation, physical residency, non-target resources, driver/pipeline overhead, asset generations, and general residency accounting remain open.

### performanceBottlenecks

Preservation-branch evidence and remaining work: The CPU scans and sorts bounded visible instances for each rendered view; one indexed draw is submitted per visible mesh group and submesh. A synthetic 1280×720 M1 Max scale report passed checks through 65,536 total instances, measuring 2.4590 ms CPU encode p95 and 0.6720 ms GPU p95 at the standard limit with 32,768 instances visible per view. Three earlier fallback-lighting and one current configured-key runs also passed exact direct-versus-graph output equality, but the graph path showed no measured performance advantage. Earlier GPU p95 tails reached 3.82 ms. GPU culling/LOD are not implemented.

### hardwareValidationGaps

Preservation-branch evidence and remaining work: A current release run on one M1 Max compiled and rendered the configured directional-key path, passed same-frame cross-layer readback, and matched direct-versus-graph output exactly at 1280×720 for 64, 256, and 1,024 instances. A separate serial offscreen scale report passed pixel/submission checks through 65,536 instances. Device-backed tests verified shared target accounting across simultaneous resize generations, command completion, and release of retained texture/pass references. Native visual presentation, interactive resize hitching, representative game content, sustained thermal study, 4K, and second-device validation remain open. The issue #58 deterministic 128×128 checker readback passed on Apple M1 Max for albedo-only, scalar-textured, metallic–roughness-mapped, and normal-mapped paths against an sRGB 188 average reference; neutral scalar and metallic–roughness mapped results matched within the test’s one-byte central RGB tolerance. This synthetic fixture does not establish authored material quality, 4K behavior, or sustained mip-generation/upload performance.

## reusable_assets_and_materials

### nextGate

Preservation-branch evidence and remaining work: Profile import/decode time, package size, upload time and texture residency on representative cleared content; then exercise a packaged asset through the visible native sample and verify its material channels from close and grazing views.

### securityRisks

Preservation-branch evidence and remaining work: JSON and binary structure, offsets, cross-references, aggregate image budgets and input files are bounded; the binary CRC is corruption detection, not authentication. Import-time image decoding remains platform-backed, and future archives or compressed formats need separate expansion budgets and path isolation.

### performanceBottlenecks

Preservation-branch evidence and remaining work: One release synthetic CPU report measured the matched 128x128 JSON and binary decode paths at p50/p95 5.760/5.947 ms and 0.521/0.538 ms; a one-map 1024x1024 V2 binary decoded at p50/p95 10.824/11.019 ms. These single-run fixtures are not representative asset baselines. GPU upload time, physical residency, mip-generation timing, and render cost remain unmeasured for authored game assets.

## game_defined_world_and_streaming

### nextGate

Preservation-branch evidence and remaining work: Replace the repeated bundled scene template with an adversarially tested, versioned sector source and bounded cancellation/streaming lifecycle. Verify connected traversal, collision/navigation continuity, and physical residency while total world extent grows and the active window stays fixed.

### technicalDebt

Preservation-branch evidence and remaining work: The consumer synchronously decodes one bundled scene template and mesh pack per active segment. WorldPosition is not integrated with simulation, general sector archives, collision, navigation, or an asynchronous streaming lifecycle. StreetPack contains small lab-only bounds and fixed procedural road assumptions.

### performanceBottlenecks

Preservation-branch evidence and remaining work: No active-set versus total-world-size scaling measurements or streaming hitch baseline.

## animation_physics_and_gameplay

### nextGate

Preservation-branch evidence and remaining work: Specify consumer-supplied rig identity, transform conventions, pose ownership, and malformed-skin validation; render and move an original synthetic rig in the native sample before adding broad gameplay kits.

## ai_native_game_creation

### nextGate

Preservation-branch evidence and remaining work: Have an independent coding agent extend the external consumer from a fresh checkout pinned to a reviewed revision, then inspect a visible native route with representative original materials and interactions.

### technicalDebt

Preservation-branch evidence and remaining work: The consumer uses experimental simulation, static scene, and mesh-catalog APIs; there is no general project template, packaging CLI, asset residency workflow, or independent-agent production trial.

### hardwareValidationGaps

Preservation-branch evidence and remaining work: One M1 Max offscreen triangle frame passed through the experimental scene and asset APIs. No independent coding agent has completed and inspected a game in a clean external project checkout or validated visible native gameplay.
