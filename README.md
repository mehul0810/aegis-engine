# AEGIS Engine
**Aculect Engine for Graphics and Interactive Simulation** (working name)

A native macOS game-engine project for Apple Silicon, built around an original, separate open-world game. This first checkpoint is an **engineering lab**, not the production-quality vertical slice or a downloadable game release.

## Run locally

Use Apple Silicon, macOS 14 or later and Xcode with Swift 6. From the checkout:

    swift test
    swift run -c release aegis-demo
    swift run -c release aegis-benchmark 3840 2160 240
    swift run -c release aegis-benchmark 3840 2160 240 --hdr
    swift run -c release aegis-benchmark --material-check
    swift run -c release aegis-benchmark --instanced-check
    swift run -c release aegis-benchmark --frontage-check
    swift run -c release aegis-benchmark --shadow-check
    swift run -c release aegis-benchmark --environment-check

The demo opens a native Metal window. Walk to the parked car, press **E** to enter, then drive to the green road markers. **W/S** forward and reverse, **A/D** turn, or use the arrow keys. Press **E** while stopped to exit, **R** to reset, **Esc** to close. The art is deliberately procedural test geometry. Run the sample from its normal graphical macOS session for presentation and input testing. The sample requests 60 FPS by default; pass `--fps 30` or `--fps 120` to request another diagnostic cadence. It reports the requested cadence and the window screen's advertised maximum separately; the maximum can be unavailable and neither value is a measurement. Actual presentation cadence and resolution depend on the display, window and workload.

For an original synthetic material swatch in the native lab, run `swift run -c release aegis-demo --material-lab`, or `--mapped-material-lab` to exercise bounded metallic–roughness and tangent-space normal maps with basic mip filtering on the decorative mesh. The normal legacy shading remains the default. `--material-check` exercises the actual Metal pipeline with synthetic same-frame readbacks, including a CPU direct-light equation reference, map channels, minification, tangent handedness, local light, texture color space and HDR resolution, plus an equal-geometry offscreen timing comparison. Neither the swatch nor the numerical check demonstrates photorealistic art quality. See [the material format](Documentation/development/static-mesh.md).

The synthetic lab can also opt the instanced road, structure shells and vehicle body into the same material reference with `swift run -c release aegis-demo --instanced-materials`. Consumers can pass `instancedMaterials: StreetInstancedMaterials(road:structures:vehicleBody:)` to `StreetRenderer`, `NativeStreetApp.run`, or `probeWindow`; each argument is an optional validated `SceneMesh.MetallicRoughness`. Omitted groups, windows, tires, road markings and unrelated instances retain their existing shading. `--instanced-check` compares independent and mixed groups, legacy and decorative controls, HDR resolution, and same-workload offscreen timing. This fixed lab palette is not a general material or scene system.

A direct `StreetRenderer` consumer can separately pass `frontageMaterial:` with a validated `StreetFrontageMaterial(buildingIndex:baseColor:metallicRoughnessMap:factors:metersPerTile:tile:)`. It applies two bounded maps to one selected exterior shell's street-facing plane. A shared optional atlas rectangle is extracted before mip generation; world-space Z/Y tiles repeat at the supplied scale. Invalid selections fail construction, and the native host is not wired to this option. `--frontage-check` renders synthetic Metal controls, checks isolation, filtering and queue behavior, and reports matched offscreen timings; pass `--evidence-dir EXISTING_DIR` to retain four PPMs without overwriting. See [the frontage decision](Documentation/adr/0011-mapped-frontage-reference.md) for channel, lifetime and budget details.

`swift run -c release aegis-demo --shadow-lab` opts into one fixed directional shadow map near the synthetic starting point; add `--filtered-shadows` to try its bounded contact-aware filter. Consumers may pass a validated `StreetDirectionalShadow` as `directionalShadow:` to the renderer or native host; `filtering: .filtered` is optional and `.hard` remains the default. Only encodes on the renderer's own command queue are accepted for this opt-in path. `--shadow-check` exercises actual offscreen Metal caster, receiver, bias, vehicle, doorway, HDR and queued-frame controls. This fixed-coverage map is not cascaded or production-ready; see [the shadow decision](Documentation/adr/0006-directional-shadow-reference.md).

To retain matched synthetic images, create an empty directory and pass `--shadow-check --evidence-dir DIRECTORY` to `aegis-benchmark`. It writes off, hard and filtered RGB8 PPM images for the edge, tire and doorway fixtures, 17 matched hard/filtered moving-caster frames, and a manifest, without overwriting existing outputs. A failed write or interrupted process may leave a partial set.

`swift run -c release aegis-demo --environment-lab` enables the three synthetic instanced material groups and a bounded analytic sky/ground reference. Consumers can pass `StreetEnvironment(upperRadiance:lowerRadiance:)` as `environment:` to the renderer or native host; it affects only opted-in metallic–roughness materials. The lab can combine it with `--mapped-material-lab` and `--shadow-lab`. This is not image-based probe lighting or calibrated exposure; see [the environment decision](Documentation/adr/0007-analytic-environment-reference.md).

`swift run -c release aegis-demo --frustum-culling` opts the bounded static street batch into a conservative CPU visibility reference. Consumers can pass `staticFrustumCulling: true` to `StreetRenderer` or the native host; callers using the renderer directly can read its `visibilityStatistics` after a successful encode. Shadow casters, actors and decorative meshes are not camera-culled. `aegis-benchmark --visibility-check` checks matched synthetic Metal frames and timing; adding `--evidence-dir EXISTING_DIR` retains fixed-size PPM captures without overwriting them. The CPU scan and extra draws can be slower, especially when most instances are visible. This is not GPU or occlusion culling; see [the visibility decision](Documentation/adr/0008-cpu-frustum-visibility-reference.md).

`aegis-benchmark --motion-check` validates the opt-in static-motion diagnostic on synthetic Metal frames. A direct renderer consumer may initialize `StreetRenderer` with `enableMotionDiagnostics: true`, create one probe with `makeMotionDiagnostic(width:height:)`, and pass it as `motionDiagnostic:` to `encode`. Submit in order and call `finishPending()` after each command completes before encoding again; check `completedFrame` before reading the texture. Signal cuts with `cameraCut()` or `resetCamera()`, and resize the probe when the target changes. Its RG channels are unjittered previous-minus-current pixel displacement, B marks a static projection, and A is zero in this default motion-only mode. Actors and decoration are unsupported. `--motion-check --evidence-dir EXISTING_DIR` retains fixed synthetic raw buffers and a manifest without overwriting outputs. See [the motion decision](Documentation/adr/0009-static-motion-diagnostic.md).

The probe can separately opt into a static depth/identity reference with `makeMotionDiagnostic(width:height:validateStaticHistory: true)`. Its A channel then marks the conservative geometric test described in [the history decision](Documentation/adr/0010-static-depth-identity-reference.md); this is not certified temporal color history. `--history-check` validates the reference on synthetic Metal frames, and `--history-check --evidence-dir EXISTING_DIR` retains bounded raw evidence without overwriting files. Treat completed identity and depth textures as read-only.

Consumers of `AegisPlatform` retain the existing 30 FPS request by default. Pass `frameRate: .sixty` or `.oneTwenty` to `NativeStreetApp.run` or `NativeStreetApp.probeWindow` to request that cadence. The request does not set drawable resolution or prove a presentation rate.

Consumers can optionally pass `cameraOccluders:` to the native host or `StreetRenderer` for bounded, world-space 3D camera-only boxes. Construct `CameraOccluders.Volume(lower:upper:)` for each box and `CameraOccluders(...)` for the set; both initializers are failable. At most 64 boxes are accepted, with finite coordinates in −1024...1024 metres and strictly ordered bounds. They affect only the on-foot camera, not simulation collision or the driving camera. If moving the eye would violate known walking-wall clearance, move in front of the player, or approach the aim point too closely, the original camera is retained; some occlusion can therefore remain. The default set is empty.

The walking continuity prototype is explicitly opt-in per renderer or native session. Pass `cameraContinuity: StreetCameraContinuityOptions(proxy:anticipation:speed:)` and the same `cameraOccluders:` to `NativeStreetApp.run` or `probeWindow`; construct a finite `CameraVisibilityProxy` for the player's own bounds. `cameraStatusChanged:` observes changes including `.tracking`, `.blocked(proxySamplesVisible:)`, `.noInitialView`, and `.invalidInput`. A blocked view retains a collision-free eye, but its proxy samples may no longer be visible. A rejected initial eye renders no frame and stays rejected until a route reset or mode change. Driving and default callers retain the existing camera. The host resets state on route reset and mode changes and accounts for elapsed time since the last committed submission, including skipped draws.

Direct `StreetRenderer` consumers use the same options and inspect `cameraStatus`; pass elapsed seconds since the last successful submission to `encode(..., elapsed:)`, commit every successful encode, and call `resetCamera()` on route resets, teleports and mode changes not observed in submitted scenes. Do not share one renderer between independent sessions. Elapsed time is capped at 1/30 second by the solver. In this opt-in path, the rendered aim direction also turns at most 2 radians per second using that capped elapsed time. When the preferred framing fails, the solver checks a bounded turn toward the proxy and rechecks physical sight lines. If the player approaches a held eye, a conservative fitting-distance margin can trigger a bounded, swept-clear move away before framing is lost. This heuristic cannot guarantee a clear path or full framing; blocked visibility remains explicit if no tested view succeeds. The limit applies between updates, not across an explicit reset or mode change. The lab can opt in with `aegis-demo --camera-continuity` or `aegis-benchmark 1280 720 240 --camera-continuity`. The benchmark labels camera mode and the comparator rejects mixed modes. The proxy samples and bounded search do not prove the full silhouette visible. Private real-scene visibility and frame-time cost remain unverified.

The search is intentionally incomplete: a synthetic wide blocker can cause `noInitialView` even though a valid eye five metres to the side can be supplied and validated with `seed`. Do not treat a blocked result as proof that no path exists. The solver bounds eye motion, not changes to the caller-supplied aim point or resulting camera orientation.

The headless benchmark exercises the same simulation and render path, checks that a scripted route finishes and that the GPU produces changing, nonempty pixel frames, and prints p50, p95, p99, maximum and the number of samples past its legacy 30 fps threshold. It renders at the requested size, serially and offscreen: **not** a presentation FPS, long-run thermal result, or proof of the M1 Max 4K/60 target. See [the verification plan](Documentation/development/first-game-gate.md).

## Code boundaries

- **AegisCore**: platform-independent game state and input types (no rendering or window APIs), fixed-step update, basic collisions, frame statistics.
- **AegisAssets**: versioned data-only street layout, with byte/count, coordinate, collision and spawn validation. This is not yet a mesh or material importer.
- **AegisMetal**: GPU resources, basic instanced rendering and camera transformation; runtime compiles only the bundled project shader.
- **AegisPlatform**: reusable AppKit entry point for native street-lab clients. Its interface is provisional.
- **AegisDemo / AegisBenchmark**: separate native interactive and repeatable offscreen clients. No publisher, account, network service, or third-party dependency.

Gameplay, authored content, and mission rules should move out of the lab domain as the original game's target takes shape. Do not grow the example scene into engine APIs accidentally.


## Repository layout

`Sources/` contains engine code, `Shaders/` owns canonical shaders, and `Samples/NativeWindow/` and `Benchmarks/GPU/` house the current executable entry points. `Tools/`, other named subsystem folders, `Vendor/`, `Scripts/` and `Configuration/` reserve space for future work. A tracked empty folder does not imply an implemented subsystem.

SwiftPM is the primary build. For CMake-based tooling, `cmake -S . -B .build/cmake` and `cmake --build .build/cmake` delegate to SwiftPM. Build the `aegis-test` target to run its tests through CMake.

See [architecture](ARCHITECTURE.md), [testing](TESTING.md), [performance](PERFORMANCE.md), [security](SECURITY.md), [roadmap](ROADMAP.md), and [contributing](CONTRIBUTING.md). A project license has not yet been selected.
