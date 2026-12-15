# Snapshot recovery and moving-camera checks

Engine revision `c521e8333cf982aa24dbab65511a9d878e11497f` ran on an Apple M1 Max with 32 GiB unified memory and macOS 27.0.1. The checks extend the [original weather fixture](snapshot-weather-evidence.md). The existing host overloads, default rendering path and deployment floor are unchanged.

## Reproduce the engine checks

Run on a Mac with Metal. The tests and benchmarks below use windowless paths.

```sh
AEGIS_TEST_NATIVE_PROBE=1 AEGIS_TEST_WARMED_LIFECYCLE=1 AEGIS_TEST_MEASURED_PRESSURE=1 swift test
swift build -c release
swift test -c release --filter 'NativeSnapshotWorkingSetTests|HeightfieldTileLODTests|SceneAtmosphereExposureTests|SceneEnvironmentTests|testFrustumKeepsBoundsWhenLargeFloatProjectionTermsCancel'
.build/release/aegis-demo --adaptive-report
.build/release/aegis-benchmark --scene-environment-check
.build/release/aegis-benchmark --scene-snapshot-check
.build/release/aegis-benchmark 3840 2160 240
```

All 754 Swift tests passed, as did 17 focused tests compiled with release optimization.

- **Core and geometry**

  [HeightfieldTile](../adr/0158-heightfield-lod-edge-transition.md) joins a full edge to a 2:1 coarser neighbor. The mesh and the surface query use the same triangles. [Tests](../../Tests/Unit/HeightfieldTileLODTests.swift) cover all four orientations, wrong adjacency, gaps and grid steps that disappear on either axis at large coordinates.
- **Platform and memory**

  When the new and old heaps fit individually but cannot coexist, [the host](../adr/0159-drained-target-resize-recovery.md) can retry after drain using the graph's observed size. [Tests](../../Tests/Rendering/NativeSnapshotWorkingSetTests.swift) check resizing in both directions, retained objects and texture charges, and impossible requests. The previous extent may be unavailable if both replacement and restoration fail.
- **Rendering and lighting**

  [Range culling](../adr/0161-snapshot-light-range-culling.md) keeps emitters whose centers are outside the camera when their range reaches the view. A two-camera regression initially submitted all four lights in every view. With culling it submits two, one and zero respectively at the first camera, the second camera and the intermediate pose. The first camera's center pixel stays unchanged. A separate regression covers cancellation in Float projections for both sphere and box tests.
- **Atmosphere**

  [Per-camera exposure](../adr/0160-camera-weather-exposure.md) integrates haze, wetting and drying, suppresses local rain on enclosure and resets on a camera cut. [The benchmark](../../Benchmarks/GPU/SceneEnvironmentReference.swift) produced five distinct moving-camera checkpoint images. Each repeated readback matched exactly. Rain is an intensity for the caller. Particle rendering and per-pixel shelter remain separate work.

## Release measurements

The 320×180 test uses the same terrain and 32 local lights for each paired measurement. Twenty-four emitters have no possible contribution. Five warmup pairs precede 30 measured pairs, alternating execution order. Readback is outside timing. The BGRA8 sRGB pixel buffers matched byte-for-byte with SHA-256 `31520b9152a8b697e3749f6d42151b3b947884ab72f8ebcbe9cb24426eed6f3b`.

| Camera culling | Submitted lights | CPU p50 / p95 (ms) | GPU p50 / p95 (ms) |
| --- | ---: | ---: | ---: |
| Off | 32 | 0.0169 / 0.0203 | 0.0814 / 0.2321 |
| On | 8 | 0.0171 / 0.0301 | 0.0607 / 0.1616 |

In this distribution GPU time fell and CPU p95 rose. The test does not predict performance for 32 overlapping lights. In the existing 1,024-instance two-view check, GPU p95 was 0.1177 ms and serial wall p95 was 1.0404 ms. The [previously observed variability](snapshot-weather-evidence.md#unchanged-workload-comparisons) remains open. The 240-frame 3840×2160 street control passed the route and image checks with GPU p95 of 0.47 ms and wall p95 of 1.13 ms.

## Separate consumer exercise

A disposable copy of a committed game source revision resolved the exact local engine revision and passed its existing offscreen smoke check. A private verification extension then used the game's terrain samples, weather timeline, textured decoration, room layout and light through the generic renderer. The extension constructed a simplified room shell and moved a scripted camera. It used a shared ledger, rejected a second target under a two-lease cap, and continued drawing with the existing target. This route submitted zero or one visible light per frame from 32 candidates. The game checkout and its original dependency files remained unchanged.

Before the measured runs, the integration plan fixed a 16.667 ms p95 limit for both GPU and serial time, a 0.1 mm maximum height difference, no indoor rain or mismatched repeated images, and sampled process and Metal ceilings of 1 GiB and 512 MiB respectively. Three unpaced 1280×720 replays each used 3,600 warmup steps and 10,800 measured steps at 60 simulation steps per simulated second. These are step counts. The runs did not last 240 wall-clock seconds. Checkpoint copies and file writes took place between timed frames and could influence later timings.

| Replay | GPU p95 (ms) | Serial p95 (ms) | Serial p99 (ms) | Sampled process peak (bytes) | Sampled Metal peak (bytes) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 0.1160 | 0.4775 | 1.1348 | 37,077,736 | 12,763,136 |
| 2 | 0.1160 | 0.4486 | 1.1588 | 36,913,896 | 12,419,072 |
| 3 | 0.1362 | 0.4617 | 1.1750 | 37,012,200 | 12,419,072 |

All 14 checkpoint pixel hashes matched across runs. The indoor rain signal was zero on 2,733 measured steps per run. Across 641 points on a graded 80 m edge, the largest sampled height difference measured 2.43 mm before joining and zero afterward. The extension rejected a shifted neighbor and retained the prior valid tile. The working-set ledger tracked 8,312,000 bytes during rendering and returned to zero after every run. Process and device readings can overlap and are sampled once every 60 simulation steps.

## Remaining qualification

This extension has no independent consumer commit and exercises only a small subset of game content. [Level 3](capability-qualification-v1.md) still requires independently maintained game adoption, a reviewed budget, reproducible physical evidence for the declared tier and a reviewer decision. Follow the [current-device capture contract](physical-mac-performance-capture.md) for presented frames. Visible resize and recovery under system pressure, mixed-corner terrain streaming, collision and navigation, densely overlapping lights and authored weather quality remain open. The offscreen replays cannot establish interactive frame delivery or visual acceptance.

See [relief and volume tests](relief-volume.md) for the separate homogeneous box pass.
