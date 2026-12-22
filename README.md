# AEGIS Engine
**Aculect Engine for Graphics and Interactive Simulation** (working name)

A native macOS game-engine project for Apple Silicon, built around an original, separate open-world game. This first checkpoint is an **engineering lab**, not the production-quality vertical slice or a downloadable game release.

## Versioning

[`VERSION`](VERSION) records the current development version as `MAJOR.MINOR.PATCH`. It is not a release tag or a promise of a stable SDK. Release tags, when approved, match that version and are never moved. Projects built on AEGIS continue to pin an exact reviewed Git revision. The Pinned Scene sample has its own macOS app version and build number.

## AI coding tools

AI coding tools can work directly in this repository. [`AGENTS.md`](AGENTS.md) is the canonical instruction source; [the capability index](Documentation/development/capability-index.json) lists what exists and its limits; the [AI-compatible development guide](Documentation/architecture/ai-compatible-development.md) describes the current workflow and gaps. The [clean-room consumer](Examples/CleanRoomGame/README.md) tests an exact SwiftPM pin and a small headless route; its candidate-checkout path loads an experimental [scene document](Documentation/development/scene-document.md), resolves a game-owned static mesh, and adapts it to the renderer input contract. No MCP gateway or model service is required. The engine does not yet provide a stable production SDK, project generator, or one-shot game builder, so agents must use the APIs and commands that exist and report unsupported requirements instead of guessing.

Games define their own world extent. The current 256 m `StreetPack` bound belongs only to a bundled lab format; it is not an engine-wide map limit. Large worlds still need game-selected streaming and resource budgets, with bounded individual inputs and active work.

## Run locally

Build on the available Apple Silicon Mac with Swift 6 and an Xcode SDK that includes Metal 4. macOS 14 remains the SwiftPM deployment target. Development and [qualification](PERFORMANCE.md) use the actual OS, GPU, display and workload under test. Neither a macOS 14 installation nor a base M1 is required to validate another configuration. The opt-in Metal 4 path requires macOS 26 and device support. The default renderer uses the existing Metal command queue.

    swift test
    swift run -c release aegis-demo --adaptive-report
    swift run -c release aegis-demo
    swift run -c release --force-resolved-versions --package-path Examples/CleanRoomGame CleanRoomGame
    swift run -c release aegis-benchmark 3840 2160 240
    swift run -c release aegis-benchmark 3840 2160 240 --hdr
    swift run -c release aegis-benchmark --static-density-report
    swift run -c release aegis-benchmark --material-check
    swift run -c release aegis-benchmark --normal-minification-report
    swift run -c release aegis-benchmark --normal-distribution-report
    swift run -c release aegis-benchmark --instanced-check
    swift run -c release aegis-benchmark --frontage-check
    swift run -c release aegis-benchmark --room-frontage-check
    swift run -c release aegis-benchmark --shadow-check
    swift run -c release aegis-benchmark --environment-check
    swift run -c release aegis-benchmark --ibl-probe-check
    swift run -c release aegis-benchmark --ibl-prefilter-report
    swift run -c release aegis-benchmark --ibl-directional-report
    swift run -c release aegis-benchmark --ibl-hdr-importance-report
    swift run -c release aegis-benchmark --static-mesh-format-check

The demo opens a native Metal window. Walk to the parked car, press **E** to enter, then drive to the green road markers. **W/S** forward and reverse, **A/D** turn, or use the arrow keys. Press **E** while stopped to exit, **R** to reset, **Esc** to close. The art is deliberately procedural test geometry. Run the sample from its normal graphical macOS session for presentation and input testing. The interactive street demo defaults to `--fps auto`. It starts at up to 60 FPS and can request 30, 60 or 120 as the active display, power, thermal state, memory and measured frame delivery allow. Use `--fps 30`, `--fps 60` or `--fps 120` for a fixed request. Recording and window smoke checks keep a fixed rate. The windowless `--adaptive-report` command prints the main display's starting request and ceiling alongside OS API availability and GPU capabilities. Actual delivered frame rate still requires [presentation measurements](Documentation/development/physical-mac-performance-capture.md).

Run `swift run -c release aegis-demo --snapshot-lab` to exercise the separate generic `RenderSceneSnapshot` path. This resizable engineering view uses an original procedural floor, rotating textured sphere and box; it renders to a bounded graph-owned color/depth generation, then copies the result to the native drawable. Each target extent change prints allocation time and logical/heap bytes. The scene is synthetic content using the current direct-light material subset, not photorealistic game art or a presentation-performance result.

Run `swift run -c release aegis-demo --snapshot-interaction-lab` and press Space when Ready. The pedestrian turns toward the sound, watches the moving box and returns after losing interest. See [perception, routing and reflection limits](Documentation/adr/0171-weather-reflections-and-pedestrian-attention.md).

Run `swift run -c release aegis-demo --snapshot-weather-lab` to see a 16-second clear, storm and recovery cycle. The camera and objects stay fixed so changes in wet paving reflections, terrain shading and distance haze are easy to compare. The scene uses one point light, one spotlight and a shared budget for renderer resources and resized targets. See the [windowless checks and limits](Documentation/development/snapshot-weather-evidence.md).

For an original synthetic material swatch in the native lab, run `swift run -c release aegis-demo --material-lab`, or `--mapped-material-lab` to exercise bounded metallic–roughness and tangent-space normal maps with basic mip filtering on the decorative mesh. The normal legacy shading remains the default. `--material-check` exercises the actual Metal pipeline with synthetic same-frame readbacks, including a CPU direct-light equation reference, map channels, minification, tangent handedness, local light, texture color space and HDR resolution, plus an equal-geometry offscreen timing comparison. Neither the swatch nor the numerical check demonstrates photorealistic art quality. See [the material format](Documentation/development/static-mesh.md).

The offline compiler accepts a documented, bounded static glTF 2.0 JSON or GLB subset with selected embedded material maps. It exports validated static meshes for the lab. The `--binary` option uses the existing AEGMSHBN encoding; direct binary commands use the distinct AEGISMSH container. Both formats are experimental and retain separate limits. See [the static mesh and importer limits](Documentation/development/static-mesh.md).

Use `aegis-benchmark --asset-pipeline-report INPUT.glb` to measure the supported import and runtime path when a Metal device is available.

`aegis-benchmark --normal-minification-report` measures how normal-map minification changes specular highlights. It compares the minified texture against the average of two separately shaded normal orientations at matched pixels. [Material reference decision](Documentation/adr/0005-metallic-roughness-reference.md#normal-minification-diagnostic).

Set `normalDistributionFiltering: true` when constructing `StreetRenderer` to try coverage-based filtering on a directly lit mapped decoration with up to four authored normal directions. Run `--normal-distribution-report` for matched offscreen motion, image-error, and cost measurements. [Normal distribution decision](Documentation/adr/0020-normal-distribution-filter.md).

The synthetic lab can also opt the instanced road, structure shells and vehicle body into the same material reference with `swift run -c release aegis-demo --instanced-materials`. Consumers can pass `instancedMaterials: StreetInstancedMaterials(road:structures:vehicleBody:)` to `StreetRenderer`, `NativeStreetApp.run`, or `probeWindow`; each argument is an optional validated `SceneMesh.MetallicRoughness`. Omitted groups, windows, tires, road markings and unrelated instances retain their existing shading. `--instanced-check` compares independent and mixed groups, legacy and decorative controls, HDR resolution, and same-workload offscreen timing. This fixed lab palette is not a general material or scene system.

A consumer can pass `frontageMaterial:` with a validated `StreetFrontageMaterial(buildingIndex:baseColor:metallicRoughnessMap:factors:metersPerTile:tile:)` to `StreetRenderer`, `NativeStreetApp.run` or `probeWindow`. It applies two bounded maps to one selected shell's street-facing plane, or to the outward faces of a room's two street-facing wall segments and lintel. The doorway and interior-facing surfaces are unchanged. A shared optional atlas rectangle is extracted before mip generation; world-space Z/Y tiles repeat at the supplied scale. Invalid selections fail renderer construction. `swift run -c release aegis-demo --frontage-lab` uses an original synthetic tile; combine it with `--window-smoke` for a non-foreground presentation check. The presentation probe does not inspect pixels: the host integration test separately compares offscreen mapped and unmapped Metal output. `--frontage-check` and `--room-frontage-check` run synthetic offscreen controls and matched timings; pass `--evidence-dir EXISTING_DIR` to retain the respective PPM comparisons without overwriting. See [the frontage decision](Documentation/adr/0011-mapped-frontage-reference.md) for channel, lifetime and budget details.

`swift run -c release aegis-demo --shadow-lab` opts into one fixed directional shadow map near the synthetic starting point; add `--filtered-shadows` to try its bounded contact-aware filter. Consumers may pass a validated `StreetDirectionalShadow` as `directionalShadow:` to the renderer or native host; `filtering: .filtered` is optional and `.hard` remains the default. Only encodes on the renderer's own command queue are accepted for this opt-in path. `--shadow-check` exercises actual offscreen Metal caster, receiver, bias, vehicle, doorway, HDR and queued-frame controls. Add `--shadow-cascades` for nested coverage or `--shadow-depth-slices` for two camera-depth ranges with an overlapping blend. Add `--shadow-caster-culling` to test independent per-map static caster selection. See [the shadow decision](Documentation/adr/0006-directional-shadow-reference.md).

To retain matched synthetic images, create an empty directory and pass `--shadow-check --evidence-dir DIRECTORY` to `aegis-benchmark`. It writes off, hard and filtered RGB8 PPM images for the edge, tire and doorway fixtures, 17 matched hard/filtered moving-caster frames, and a manifest, without overwriting existing outputs. A failed write or interrupted process may leave a partial set.

`swift run -c release aegis-demo --environment-lab` enables the three synthetic instanced material groups and a bounded analytic sky/ground reference. Consumers can pass `StreetEnvironment(upperRadiance:lowerRadiance:)` as `environment:` to the renderer or native host; it affects only opted-in metallic–roughness materials. The lab can combine it with `--mapped-material-lab` and `--shadow-lab`. This is not image-based probe lighting or calibrated exposure; see [the environment decision](Documentation/adr/0007-analytic-environment-reference.md).

Use `aegis-demo --diffuse-linear-srgb-hdr INPUT.hdr` to load a bounded RGBE image for diffuse PBR lighting. See [the HDR input contract](Documentation/adr/0051-bounded-rgbe-diffuse-input.md). Direct renderer clients can update or crossfade global diffuse probes using the [probe API](Documentation/adr/0021-diffuse-image-probe.md#global-crossfades).

`aegis-benchmark --ibl-probe-check` separately compares a synthetic directional HDR image against the analytic environment and a numerical reference on three offscreen material swatches. Add `--evidence-dir EXISTING_DIR` to retain bounded tone-mapped PPMs without overwriting. This expensive fixed-normal experiment does not enable an image probe in the renderer; see [the probe decision](Documentation/adr/0017-hdr-probe-offscreen-reference.md).

`aegis-benchmark --ibl-prefilter-report` compares a prefiltered environment and BRDF lookup with the 64-sample GPU reference and a higher-sample CPU integral at several viewing angles. Add `--evidence-dir EXISTING_DIR` to capture matched images and the full JSON report. The report includes the failed directional quality cases and the measured GPU cost. [Prefilter evaluation](Documentation/adr/0018-prefiltered-probe-evaluation.md).

`aegis-benchmark --ibl-directional-report` compares a view-dependent MIS estimator for bounded analytic probe lobes with the two preceding probe methods. Its current gate covers 84 synthetic cases, including held-out views, rotated normals and a two-lobe probe, against an independent CPU hemisphere oracle. The candidate passes these cases but its isolated 4K GPU cost leaves inadequate headroom for runtime use. Use `--evidence-dir EXISTING_DIR` for the JSON measurements. See the [original directional sampling decision](Documentation/adr/0019-directional-probe-sampling.md) and the [expanded independent-oracle evaluation](Documentation/adr/0018-prefiltered-probe-evaluation.md).

`aegis-benchmark --ibl-hdr-importance-report` checks a CPU-only arbitrary-HDR alias MIS reference against an independent hemisphere oracle. It uses synthetic 64×32 maps and passes 96 map/view/material cases at 1,024 samples per proposal across eight deterministic sequence shifts. This does not measure GPU performance or establish a runtime sample budget. See [ADR 0072](Documentation/adr/0072-arbitrary-hdr-specular-mis-reference.md).

`aegis-benchmark --ibl-hdr-heldout-report` checks two frozen synthetic HDR maps against a double-precision GGX hemisphere oracle across 48 smooth-metal cases, comparing NDF-GGX MIS with view-aware visible-normal MIS. Its optional Metal profile measures only BRDF evaluation and bilinear environment lookup for CPU-precomputed samples. Both methods currently miss the held-out tolerance at 1,024 samples per proposal; this report does not enable renderer lighting. See [the frozen gate](Documentation/adr/0091-held-out-hdr-specular-gate.md) and [the reference figure](Documentation/development/heldout-hdr-specular-reference.svg).

`swift run -c release aegis-demo --filter-street-grain` reduces shimmer from fine procedural grain as the camera moves. The native street host’s `runReportingStartupFailure` overload with `cadence`, `probeWindow` and `StreetRenderer` accept `filterStreetGrain: true`. The default stays off. Run `swift run -c release aegis-benchmark --street-grain-check` for the [moving road comparison](Documentation/adr/0257-street-grain-filter.md).

`swift run -c release aegis-demo --frustum-culling` opts the bounded static street batch into a conservative CPU visibility reference. Consumers can pass `staticFrustumCulling: true` to `StreetRenderer` or the native host; callers using the renderer directly can read its `visibilityStatistics` after a successful encode. Shadow casters, actors and decorative meshes are not camera-culled. `aegis-benchmark --visibility-check` checks matched synthetic Metal frames and timing; adding `--evidence-dir EXISTING_DIR` retains fixed-size PPM captures without overwriting them. The CPU scan and extra draws can be slower, especially when most instances are visible. This is not GPU or occlusion culling; see [the visibility decision](Documentation/adr/0008-cpu-frustum-visibility-reference.md).

`aegis-benchmark --motion-check` validates the opt-in static-motion diagnostic on synthetic Metal frames. A direct renderer consumer may initialize `StreetRenderer` with `enableMotionDiagnostics: true`, create one probe with `makeMotionDiagnostic(width:height:)`, and pass it as `motionDiagnostic:` to `encode`. Submit in order and call `finishPending()` after each command completes before encoding again; check `completedFrame` before reading the texture. Signal cuts with `cameraCut()` or `resetCamera()`, and resize the probe when the target changes. Its RG channels are unjittered previous-minus-current pixel displacement, B marks a static projection, and A is zero in this default motion-only mode. Actors and decoration are unsupported. `--motion-check --evidence-dir EXISTING_DIR` retains fixed synthetic raw buffers and a manifest without overwriting outputs. See [the motion decision](Documentation/adr/0009-static-motion-diagnostic.md).

The probe can separately opt into a static depth/identity reference with `makeMotionDiagnostic(width:height:validateStaticHistory: true)`. Its A channel then marks the conservative geometric test described in [the history decision](Documentation/adr/0010-static-depth-identity-reference.md); this is not certified temporal color history. `--history-check` validates the reference on synthetic Metal frames, and `--history-check --evidence-dir EXISTING_DIR` retains bounded raw evidence without overwriting files. Treat completed identity and depth textures as read-only. The experimental `historySampling: .conservativeSubpixel` option uses a wider identity footprint, four depth samples and view-angle checks; strict nearest sampling remains the default. Run `aegis-benchmark --subpixel-history-check` for synthetic positive and negative Metal controls, with `--evidence-dir EXISTING_DIR` to retain bounded raw data. Neither mode certifies temporal color history; see [the subpixel decision](Documentation/adr/0012-subpixel-history-reference.md).

`aegis-benchmark --jitter-reference-check` separately runs an analytic planar sampling experiment, including a fixed half-pixel camera pan, unseen material patterns, synthetic occlusion and a cut. Add `--evidence-dir EXISTING_DIR` to retain bounded raw frames and a manifest without overwriting existing files. Its exact box-filter reference avoids texture mip ambiguity, but the experiment does not use StreetRenderer or enable temporal antialiasing in the engine. See [the sampling decision](Documentation/adr/0013-analytic-jitter-reference.md).

`aegis-benchmark --street-temporal-check` compares jitter-only and one-frame static history on synthetic textured street walls using the actual renderer. A same-resolution 16×16 raster-shift reference uses the same material, mip chain and implicit sampler; smaller grids check convergence. Add `--evidence-dir EXISTING_DIR` for bounded raw frames, camera matrices and controls without overwriting files. This package-only offscreen experiment does not enable temporal rendering in the native host; see [the decision](Documentation/adr/0014-street-temporal-reference.md).

`aegis-benchmark --rigid-motion-check` validates a separate fixed synthetic-car motion pass using actual current and previous engine camera and part transforms. It compares strict and experimental subpixel previous-visibility checks, lifecycle and fault controls, and an independent CPU projection. Add `--evidence-dir EXISTING_DIR` to retain bounded buffers and a manifest without overwriting. This does not add a general dynamic-entity identity or alter the public renderer; see [the rigid-motion decision](Documentation/adr/0015-rigid-motion-reference.md).

`aegis-benchmark --metalfx-pilot` runs a separate offscreen temporal-upscaling experiment with a synthetic street and fixed car on a supported MetalFX device. It checks combined static/car motion, jitter, reactive masks, reveal/reset controls, and a conservative current-only fallback. Add `--evidence-dir EXISTING_DIR` to retain bounded inputs and outputs without overwriting. This does not enable MetalFX in the engine or native host; see [the pilot decision](Documentation/adr/0016-metalfx-offscreen-pilot.md).

Consumers of `AegisPlatform` retain the existing 30 FPS request by default. Pass `frameRate: .sixty` or `.oneTwenty` to `NativeStreetApp.run` or `NativeStreetApp.probeWindow` to request that cadence. The request does not set drawable resolution or prove a presentation rate.

Consumers can optionally pass `cameraOccluders:` to the native host or `StreetRenderer` for bounded, world-space 3D camera-only boxes. Construct `CameraOccluders.Volume(lower:upper:)` for each box and `CameraOccluders(...)` for the set; both initializers are failable. At most 64 boxes are accepted, with finite coordinates in −1024...1024 metres and strictly ordered bounds. They affect only the on-foot camera, not simulation collision or the driving camera. If moving the eye would violate known walking-wall clearance, move in front of the player, or approach the aim point too closely, the original camera is retained; some occlusion can therefore remain. The default set is empty.

The walking continuity prototype is explicitly opt-in per renderer or native session. Pass `cameraContinuity: StreetCameraContinuityOptions(proxy:anticipation:speed:)` and the same `cameraOccluders:` to `NativeStreetApp.run` or `probeWindow`; construct a finite `CameraVisibilityProxy` for the player's own bounds. `cameraStatusChanged:` observes changes including `.tracking`, `.blocked(proxySamplesVisible:)`, `.noInitialView`, and `.invalidInput`. A blocked view retains a collision-free eye, but its proxy samples may no longer be visible. A rejected initial eye renders no frame and stays rejected until a route reset or mode change. Driving and default callers retain the existing camera. The host resets state on route reset and mode changes and accounts for elapsed time since the last committed submission, including skipped draws.

Direct `StreetRenderer` consumers use the same options and inspect `cameraStatus`; pass elapsed seconds since the last successful submission to `encode(..., elapsed:)`, commit every successful encode, and call `resetCamera()` on route resets, teleports and mode changes not observed in submitted scenes. Do not share one renderer between independent sessions. Elapsed time is capped at 1/30 second by the solver. In this opt-in path, the rendered aim direction also turns at most 2 radians per second using that capped elapsed time. When the preferred framing fails, the solver checks a bounded turn toward the proxy and rechecks physical sight lines. If the player approaches a held eye, a conservative fitting-distance margin can trigger a bounded, swept-clear move away before framing is lost. This heuristic cannot guarantee a clear path or full framing; blocked visibility remains explicit if no tested view succeeds. The limit applies between updates, not across an explicit reset or mode change. The lab can opt in with `aegis-demo --camera-continuity` or `aegis-benchmark 1280 720 240 --camera-continuity`. The benchmark labels camera mode and the comparator rejects mixed modes. The proxy samples and bounded search do not prove the full silhouette visible. Private real-scene visibility and frame-time cost remain unverified.

The search is intentionally incomplete: a synthetic wide blocker can cause `noInitialView` even though a valid eye five metres to the side can be supplied and validated with `seed`. Do not treat a blocked result as proof that no path exists. The solver bounds eye motion, not changes to the caller-supplied aim point or resulting camera orientation.

The headless benchmark exercises the same simulation and render path, checks that a scripted route finishes and that the GPU produces changing, nonempty pixel frames, and prints p50, p95, p99, maximum and the number of samples past its legacy 30 fps threshold. It renders at the requested size, serially and offscreen: **not** a presentation FPS, long-run thermal result, or proof of the M1 Max 4K/60 target. See [the verification plan](Documentation/development/first-game-gate.md).

## Code boundaries

See the generated [repository ownership map](Documentation/development/repository-ownership.md) for current SwiftPM targets, their source/resource paths, consumer entry points, supported asset and shader workflows, and empty placeholders. The map is checked against `Package.swift` in CI; the [capability registry](Documentation/development/capability-index.json) describes evidence and maturity limits.

Gameplay, authored content, and mission rules should move out of the lab domain as the original game's target takes shape. Do not grow the example scene into engine APIs accidentally.


## Repository layout

The layout follows its owners rather than directory names: some code lives in AegisCore, some workflows live under `Scripts/`, and some tracked directories are still empty placeholders. The generated ownership map shows the distinction and links placeholders to relevant roadmap work.

SwiftPM is the primary build and owns target, source, resource, and dependency declarations. CMake only wraps SwiftPM: `cmake -S . -B .build/cmake` followed by `cmake --build .build/cmake` delegates to `swift build -c release`; build the `aegis-test` target to delegate to `swift test`.

See [architecture](ARCHITECTURE.md), [testing](TESTING.md), [performance](PERFORMANCE.md), [security](SECURITY.md), [roadmap](ROADMAP.md), and [contributing](CONTRIBUTING.md). A project license has not yet been selected.

Open two trusted local mesh packs with `swift run -c release aegis-demo --mesh-gallery LEFT.mesh.json RIGHT.mesh.json`. The gallery uses an explicit camera and no sample gameplay; it expects metre-scale assets authored around the local origin. Add `--window-smoke` for the background presentation probe or `--hdr-resolve` for the reference HDR scene path. Choose `--pbr-neutral STOPS` for the opt-in PBR Neutral HDR-to-SDR path with manual exposure instead of `--hdr-resolve`. Choose `--auto-exposure` for the metered neutral resolve. `--exposure-transition-check` compares it with fixed exposure through the same scripted Metal camera path.

Add `--gallery-controls` to move the camera with WASD or the arrow keys, switch sides with E, and reset with R. A consumer can pass its own main-actor update to `NativeStreetScene` and inject the same bounded input with `NativeStreetSceneSession.advance` for headless tests.

See the [standalone pinned scene sample](Samples/PinnedScene/README.md) for a separate SwiftPM consumer with a versioned fixture, a deterministic playable objective, offscreen Metal readback checks, and a native window smoke.

Run `swift run -c release aegis-demo --temporal-lab` for the opt-in HDR temporal sample. Use A/D or the left and right arrows to move the foreground panel and camera, and R to reset. Run `--temporal-lab-check` for headless Metal checks, `--temporal-lab-report` for matched offscreen timing at 720p and 4K, or `--temporal-residency-report` for repeated resize and post-teardown memory. Add `--window-smoke` to the lab for a background presentation probe. [Temporal reference and limits](Documentation/adr/0015-rigid-motion-reference.md#native-hdr-temporal-lab).

For matched temporal and current HDR presentation captures, run the lab twice with the same `--fps 60` request and a new `--record-presentation OUTPUT_FILE` each time. Add `--current-only` to the control. The summary reports the paths used by valid presentations, the observed dimensions, and missing or invalid data. Close the lab to write the interval file.

Run `swift run -c release aegis-demo --hardware-report` for a versioned JSON snapshot of CPU, memory, thermal, Metal and display capabilities. It works without creating a window. See [the capability report contract](Documentation/adr/0047-native-hardware-report.md). Game tools can use the report with the [measured quality advisor](Documentation/adr/0050-measured-quality-advice.md).

Run `swift run -c release aegis-benchmark --world-window-check` to traverse two synthetic routes with one game-defined active sector budget. Run `--world-crossing-check` on Metal to compare fixed-pose rebasing, a sector change, and individual GPU mesh admission and eviction offscreen. See [the sector residency contract](Documentation/adr/0046-game-owned-sector-residency.md).
Use `--world-stream-check` for the headless, bounded asynchronous loader.
Run `aegis-demo --async-sector-route` for the opt-in native route or
`--async-sector-route-check` for the deterministic seam and reset checks.
Use `--streamed-sector-route` for the bundled sector mesh loading, upload
and eviction sample. `--streamed-sector-route-check` runs it with scripted input and
offscreen Metal readback. `--streamed-sector-route-report` repeats eight
cycles and reports update timing, peak logical residency, and memory snapshots.
Add `--goal-pack PACK` to stream the [compiled storefront fixture](Documentation/adr/0055-native-streamed-sector-meshes.md#compiled-mapped-asset-control).
The [two-cell storefront benchmark](Documentation/development/two-cell-storefront.md)
compares a Blender-authored change in both native placements without opening a window.
See [the async loading contract](Documentation/adr/0053-asynchronous-sector-loading.md) for request, cancellation and retry behavior.

Run `swift run -c release aegis-demo --sector-route` for the opt-in native lane. Use A/D or
arrows to move, E at the amber beacon, and R to reset. `--sector-route-check` runs the same
game update headlessly and prints the boundary, collision, objective, and reset checkpoints.

Run `swift run -c release aegis-benchmark --skinning-reference` on Metal for the checked synthetic rig and CPU silhouette comparison. Direct renderer consumers can opt into
`StreetMeshSkin` and `encodeSkinned` for one registered mesh and an explicit pose. See [the skinning reference](Documentation/adr/0048-skeleton-and-skin-binding.md).

Run `swift run -c release aegis-demo --rig-lab` for the game-owned pose sample. Use A/D or arrows to scrub the arm clip, E to switch pose, and R to reset. Run `--rig-clip-check` for the headless control check. See the [rig authoring pack](Documentation/development/skinned-mesh.md) for the format, Blender export command, and loading API.

For a single [diagnostic mannequin](Documentation/development/skinned-mesh.md#diagnostic-locomotion), run `swift run -c release aegis-demo --rig-lab --locomotion --curb`. E pauses or resumes and R restarts. Use `--rig-clip-check --locomotion --curb` for the offscreen Metal replay. Add `--slow` for half speed or `--warm` for the alternate light.
