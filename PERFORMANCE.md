# Performance

Use the available Apple Silicon Mac for development and qualification. Freeze each claim to the measured device, OS, display mode, release build, workload, output size and visual floor. macOS 14 is a deployment target. A physical macOS 14 installation or base M1 is needed only to claim results for that specific configuration.

For a fixed native baseline, use the [`current_device` profile](Documentation/development/physical-mac-performance-capture.md). Choose a target the active display supports within 3840×2160 at 30, 60 or 120 fresh FPS. Require three matching warmed runs, distinct rendered and presented frames, image review and a frozen threshold profile before qualifying the target. The current streamed sector replay fixture runs at 60 Hz only. A valid diagnostic report alone leaves performance unverified.

The M1 Max 32 GB reference goal remains sustained 3840×2160 output at 60 fresh FPS (16.67 ms per frame). Compare qualified reconstruction against native output at the same settings. The 8 GiB process-footprint experiment on that Mac and the physical base M1 8 GB reconstructed 4K/30 target are independent profiles. A process cap cannot establish results for an 8 GB machine. Record process footprint, logical residency, Metal allocations and system pressure separately because unified memory counters can overlap.

## Interactive cadence

The street, sector, rig and snapshot demos opt into [adaptive scheduling](Documentation/adr/0153-adaptive-host-cadence.md). The street demo also accepts `--fps auto` or a fixed `--fps 30|60|120`. Existing street and snapshot host entry points keep their fixed 30 and 60 FPS defaults respectively. Pass `cadence: .adaptive(maximum: .oneTwenty)` to the new `runReportingStartupFailure` overload to adapt an interactive session. Recordings and smoke tests keep their fixed request. The windowless `aegis-demo --adaptive-report` command describes the starting request and the main display's current limits. An interactive window follows its own screen.

The controller adjusts only the requested cadence. The sample uses a resizable window. Record internal, output, drawable and display dimensions separately. Count fresh, repeated and interpolated frames separately. The offscreen benchmark retains its historical 30 FPS counter. Measure p50/p95/p99, hitches, memory and thermals in a visible, warmed native run before claiming playable performance. See the [first-game gate](Documentation/development/first-game-gate.md).

No accepted physical threshold profile, actual adaptive capture or completed hardware qualification is currently recorded.

## Offscreen benchmarks

`aegis-benchmark --scene-environment-check` renders a 320×180 heightfield, verifies dry, wet, haze and local-light pixel controls, and times six configurations. It uses five warmup frames and 30 serial samples per configuration. An additional [paired test](Documentation/development/snapshot-recovery-evidence.md) alternates the order of culling enabled and disabled for the same 32 lights and requires identical pixel bytes. The CPU interval begins at frame creation and ends after submit. GPU duration covers the Metal command. Readbacks are separate from timing. See the [measured results and limits](Documentation/development/snapshot-weather-evidence.md).

`aegis-benchmark --scene-snapshot-check` validates and measures the generic `RenderSceneSnapshot` Metal path. It renders one synthetic two-mesh snapshot through two camera views and selected layer masks at 1280×720, with 64, 256, and 1,024 total input instances. Half the instances are visible in each view. Each view carries a distinct synthetic red or green directional key. A pre-timing GPU readback checks that the selected red and green layers appear and do not leak into each other's output. Each timing sample uses one command buffer with two render encoders; readback is excluded. The run performs 10 warmups and 120 serial samples per tier and reports CPU command creation plus encode, CPU encode, GPU command-buffer time, and end-to-end serial wall time from command creation through encode, commit, and GPU wait. Visible-instance and draw-call counts are per view; the CPU, GPU, and wall samples cover the two-view pair. Logical renderer bytes, Metal target allocation sizes, and the queried device working-set recommendation are also reported.

The fixture now supplies red and green per-view key lights at relative intensity 3. On 2026-11-30, the current release binary rendered this configured-key path on an Apple M1 Max with macOS 27.0.1. Its pre-timing GPU readback passed the selected-layer and cross-layer checks. This one 1280×720 run used 10 warmups and 120 serial two-view samples per tier; all rows submit one draw per view. The table is single-run smoke evidence, not a production baseline.

| Total inputs | Visible per view | CPU command+encode p50 / p95 (ms) | CPU encode p50 / p95 (ms) | GPU p50 / p95 / p99 (ms) | Serial wall p50 / p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 64 | 32 | 0.0206 / 0.0217 | 0.0198 / 0.0207 | 0.1029 / 0.1109 / 0.1142 | 0.3599 / 0.3962 |
| 256 | 128 | 0.0295 / 0.0353 | 0.0286 / 0.0340 | 0.1045 / 0.1149 / 0.1165 | 0.3704 / 0.4288 |
| 1,024 | 512 | 0.0619 / 0.0681 | 0.0610 / 0.0672 | 0.0975 / 0.1046 / 0.1118 | 0.4102 / 0.4516 |

Renderer logical resources were 147,864 bytes, color and depth targets were 15,990,784 bytes, and the reported device working-set recommendation was 26,800,603,136 bytes. Earlier fallback-lighting runs showed unexplained multi-millisecond p95/p99 outliers; one configured-key run does not resolve that variability. This offscreen synthetic workload does not establish visible presentation, sustained cadence, thermals, authored-asset quality, 4K performance, or production performance.

### Standard renderer input budget scale probe

Run `swift run --disable-sandbox -c release aegis-benchmark --scene-snapshot-scale-report` to measure scene submission through the standard renderer input limit. It uses 1,024, 4,096, 16,384, and 65,536 total snapshot instances at 1280×720, two camera views, five warmups, and 30 serial samples per tier. Each view selects half the instances and submits one draw call. A pre-timing readback checks the configured red/green key output and cross-layer isolation. The renderer keeps the same 65,536-instance transform-buffer budget for every tier; the reported renderer byte count includes its three in-flight buffers. This is a synthetic scale probe, not a game workload.

On 2026-11-30, the release run passed image and submission-count checks on an Apple M1 Max with macOS 27.0.1. It reported 9,437,592 logical renderer bytes and 15,990,784 allocated color/depth target bytes. The maximum tier uses the current standard input limit, with 32,768 visible instances in each view:

| Total inputs | Visible per view | CPU encode p50 / p95 (ms) | GPU p50 / p95 / p99 (ms) | Serial wall p50 / p95 (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 1,024 | 512 | 0.0567 / 0.0696 | 0.0926 / 0.4737 / 0.5593 | 0.3775 / 0.8342 |
| 4,096 | 2,048 | 0.1682 / 0.2058 | 0.1420 / 0.2006 / 0.4112 | 0.5468 / 0.8412 |
| 16,384 | 8,192 | 0.6139 / 0.6887 | 0.2665 / 0.4370 / 0.4738 | 1.1775 / 1.3276 |
| 65,536 | 32,768 | 2.3555 / 2.4590 | 0.4762 / 0.6720 / 0.6816 | 3.2155 / 3.6748 |

This single serial run bounds the present CPU scan, sort, and upload path at the standard input limit on one Apple GPU. The fixture has two simple meshes, one visible mesh group per view, flat materials, and no display presentation. It does not establish frame cadence, authored-scene performance, sustained thermals, 4K performance, or production readiness. See the renderer capability entry in [the capability index](Documentation/development/capability-index.json).

### Generic scene LOD comparison

Run `swift run --disable-sandbox -c release aegis-benchmark --scene-snapshot-lod-report` on a Metal device to compare full-detail submission with opt-in CPU LOD selection. It uses the same 1280×720 two-view snapshots at 256, 1,024, and 4,096 instances; each instance uses a planar mesh tessellated to 512 triangles in full detail and a two-triangle coarse level. The selected error budget is 0.5 pixels, including the planner's coordinate-dependent Float allowance. Each tier checks byte-identical full-detail and LOD readbacks, red/green layer isolation, submitted instance and triangle counts, and draw calls before timing. Five warmup pairs and 30 measured pairs alternate path order; the report prints CPU encode, GPU, and serial wall p50/p95 (and GPU p99).

The local macOS release phase runs this report to catch image or submission regressions. Its timings are runner-specific and are not a reference Apple Silicon result. The fixture does not measure authored geometry, transition stability, display cadence, thermals, or production performance.

For revision-bound timing pairs, run `python3 Scripts/test-scene-snapshot-lod-technique-evidence.py "$(swift build -c release --show-bin-path)/aegis-benchmark" "$(git rev-parse HEAD)"` after building that revision. Each tier's JSON retains all 30 measured pairs in execution order, with the first path and both paths' CPU encode, GPU command-buffer, and serial wall times. The checker reports nearest-rank p50 and p95 of the per-pair LOD minus full-detail deltas, plus the number of pairs where LOD was faster. Negative deltas favor LOD. Use these to inspect within-run variation alongside the per-path percentiles. The checker validates completeness, ordering and measurements without gating on speed.

For each metric the checker also reports paired p50 and how often LOD was faster in the 15 LOD-first pairs and the 15 full-detail-first pairs. It flags opposite median signs because the pooled result can hide a reversal between the two orders. Treat this split as a diagnostic for the run. It cannot isolate the effect of execution order from other changes during sampling.

To compare two saved runs offline, first capture each built revision with `AEGIS_BENCHMARK_RUNNER_CLASS` set when invoking the checker. Use the same label for the same capture environment, for example `virtual:lab-arm64`. The default local suite omits the label. Run the checker separately with an accurate environment label and save its stdout for each capture. Then run:

```sh
python3 Scripts/test-scene-snapshot-lod-technique-evidence.py --compare baseline.log candidate.log
```

The checker requires all three ordered tiers and matching fixture digests, resolution, submission counts, timing protocol, build configuration, runner class, Metal device label, and OS. It reports p50 and p95 for the same path and metric across both revisions only after both logs pass. A missing sample blocks the comparison. A measured zero CPU encode time is valid. The additive `timingEvidence` fields keep existing single-run evidence readable. Older packets without the timing protocol or capture-time runner label are ineligible for comparison. Runner labels describe the recorded environment, with no hardware attestation. Matching hosted logs support diagnostics for those runs. Physical performance still needs physical captures.

Add `--receipt-json comparison.json` to the offline comparison to save a local `aegis-lod-comparison` receipt with `schemaVersion: 1`. Each `captureSHA256` covers the exact bytes of its input log, including line endings. The receipt records both engine revisions and the compatibility verdict. For a comparable pair, each row gives the baseline and candidate nearest-rank p50 and p95 in milliseconds and the delta as candidate minus baseline. Rank is the ceiling of percentile × sample count in the ascending list, using one-based indexing. The delta is computed from the two percentile values before console rounding. If both captures validate but fail compatibility, the receipt records `incompatible` and the reason, and the command exits with status 2 without timing rows. Invalid inputs produce no receipt. Choose a new output path. The option preserves console output and uses the saved logs without rendering new frames.

Add `--require-distinct-timings` to reject identical measured samples at any matching instance tier after checking compatibility. The checker sorts the 30 numeric measurement pairs at each tier, keeping both paths and all three metrics together. Log text, revision labels, and reordering those pairs cannot make a copied sample set pass. A match exits with status 2 and prints no timings. With `--receipt-json`, the optional `distinctTimingCheck` field records `passed` or `rejected` and lists the identical instance tiers. A rejected pair can still have a `comparable` compatibility verdict. Ordinary `--compare` still supports inspecting the same log twice. This check detects identical sample sets. Different values alone do not verify when or where a capture ran.

For repeat capture on a local Mac, set `AEGIS_BENCHMARK_RUNNER_CLASS`
to match the measured environment and use the same release build for both runs.

    python3 Scripts/test-scene-snapshot-lod-technique-evidence.py --verify-two-captures \
        "$(swift build -c release --show-bin-path)/aegis-benchmark" "$(git rev-parse HEAD)"

The checker runs the benchmark twice, verifies distinct timing digests,
compares both captures and rejects an altered fixture digest. Push trailers
no longer schedule Metal work. For later comparisons, save the lines
between each `Begin LOD capture` and `End LOD capture` as separate files.

Three release runs on 2026-12-01 passed the readback and submission checks on an Apple M1 Max with macOS 27.0.1. The table shows the minimum–maximum p50 and p95 values across those runs; GPU p99 shows the full range. LOD submitted 256× fewer triangles at every tier. CPU encode p50 was higher for LOD in every paired run; GPU p50 and serial wall p50 were lower in every paired run, but p95 tails varied substantially:

| Instances | Path | Submitted triangles/view | CPU encode p50 / p95 (ms), range | GPU p50 / p95 / p99 (ms), range | Serial wall p50 / p95 (ms), range |
| ---: | :--- | ---: | ---: | ---: | ---: |
| 256 | full | 65,536 | 0.0300–0.0307 / 0.0364–0.1591 | 0.1609–0.1615 / 0.1658–0.2865 / 0.3236–0.4695 | 0.4113–0.4236 / 0.4629–0.7500 |
| 256 | LOD | 256 | 0.0373–0.0380 / 0.0463–0.1082 | 0.0960–0.1015 / 0.1117–0.7635 / 0.4687–1.0351 | 0.3552–0.3632 / 0.7401–1.0556 |
| 1,024 | full | 262,144 | 0.0605–0.0618 / 0.0698–0.0772 | 0.1891–0.4399 / 0.1999–0.9825 / 0.2477–0.9978 | 0.4648–0.7465 / 0.8411–1.2952 |
| 1,024 | LOD | 1,024 | 0.0877–0.0885 / 0.0958–0.1168 | 0.0752–0.0951 / 0.0868–0.3407 / 0.3422–0.5317 | 0.4102–0.4270 / 0.4796–0.6213 |
| 4,096 | full | 1,048,576 | 0.1792–0.1836 / 0.2074–0.2510 | 0.4300–1.3525 / 0.6970–2.0674 / 0.9365–2.1235 | 0.9016–1.8023 / 1.1357–2.5699 |
| 4,096 | LOD | 4,096 | 0.2897–0.2993 / 0.3261–0.3458 | 0.0852–0.1441 / 0.1100–0.5370 / 0.1490–0.6514 | 0.6378–0.6884 / 0.8073–1.0546 |

Treat this as evidence that the planner selects the intended coarse mesh and that this planar fixture can reduce GPU work, not as a general frame-time improvement. Production meshes, materials, transitions, and presentation remain unmeasured. Native visual review of the sample remains open because the desktop was locked. Reassess on a representative consuming-game scene and target configuration before relying on LOD for a frame budget.

An ordered-input fast-path prototype was tested against this workload and removed after three release runs raised full-tier CPU encode p95 to 4.0042–4.0954 ms. Three follow-up runs with the existing sort measured 2.3644–2.5445 ms p95 at 65,536 inputs, confirming the prototype was a regression on this target. One follow-up also showed GPU p95 tails above 1.4 ms, reinforcing that this short serial fixture has run-to-run timing variability.

Five historical fallback-lighting release invocations on an Apple M1 Max with macOS 27.0.1 on 2026-11-30 passed image and submission-count checks. Each view submitted 32, 128, or 512 instances in one draw call. The table gives the range across the latest three runs after adding strict cross-layer image checks. Two earlier invocations used the same timed workload before that check and reporting cleanup; they showed GPU p95 of 2.38–3.32 ms and serial wall p95 of 2.67–3.62 ms. The latest three had lower p95 values but GPU p99 reached 0.93 ms. This run-to-run spread is unexplained and should be treated as a measurement limitation.

| Total inputs | Visible per view | CPU encode p50 / p95 (ms) | GPU p50 / p95 / p99 (ms) | Serial wall p50 / p95 (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 64 | 32 | 0.0202–0.0230 / 0.0259–0.0492 | 0.0704–0.0952 / 0.1072–0.2704 / 0.1107–0.4852 | 0.3224–0.3533 / 0.3881–0.5605 |
| 256 | 128 | 0.0283–0.0339 / 0.0354–0.0639 | 0.0660–0.0868 / 0.0752–0.1204 / 0.0990–0.9346 | 0.3330–0.3418 / 0.3920–0.5265 |
| 1,024 | 512 | 0.0540–0.0545 / 0.0595–0.0702 | 0.0710–0.0931 / 0.0798–0.1115 / 0.2387–0.3374 | 0.3703–0.3758 / 0.4377–0.4980 |

The renderer reported 147,864 logical resource bytes; the two color and two depth targets reported 15,990,784 allocated bytes in total. The queried device working-set recommendation was 26,800,603,136 bytes. These figures cover this small fixture and exclude driver and pipeline allocations from the renderer's logical-byte count. The earlier 2.38–3.32 ms GPU p95 tails show why medians alone are insufficient; their source is not isolated. This short serial offscreen run is neither a frame-pacing result nor a representative game workload, performance target, or production baseline. Visible presentation, thermals, authored assets, other Apple GPUs, and 4K remain unverified.

### Direct versus graph-owned scene targets

Run `swift run --disable-sandbox -c release aegis-benchmark --scene-snapshot-graph-check` for a matched comparison between caller-owned color/depth textures and `SceneSnapshotRenderTargetSet`. It uses the same renderer, 1280×720 workload and prebuilt pass descriptors on both paths, with two views in one command buffer, 10 warmups and 120 measured samples per path for 64, 256 and 1,024 total input instances. Direct and graph submissions alternate order. A GPU readback requires exact byte-for-byte output equality before timing; image capture is excluded from measured samples. CPU encode p50/p95, GPU command-buffer p50/p95/p99, and serial wall p50/p95 are reported. Each view has one draw call.

The scheduled comparison uses separate presentation textures and readback buffers.
Direct encoding performs one manual blit per view. The graph path calls
`encodeScheduled` and `encodeResolve` for the same work. Each tier requires
identical final bytes, the expected red and green views, one draw per view,
and unchanged graph reservations (32 MiB per generation, 64 MiB aggregate).
Timing is diagnostic. No speedup threshold or production frame budget is inferred.

On Apple M1 Max, macOS 27.0.1, Swift 6.4 release, the repeat after compilation
finished measured the following command-buffer GPU times. Both paths passed
all parity checks. Graph reservations stayed at 15,990,784 bytes.

| Instances | Direct p50 / p95 / p99 ms | Scheduled p50 / p95 / p99 ms |
|---:|---:|---:|
| 64 | 0.1875 / 0.2022 / 0.2498 | 0.1881 / 0.1983 / 0.2078 |
| 256 | 0.1529 / 0.1972 / 0.2674 | 0.1526 / 0.1959 / 0.2564 |
| 1024 | 0.1256 / 0.1439 / 0.1970 | 0.1253 / 0.1441 / 0.1757 |

Both views clear color and depth, store color and discard depth. Across two
views that means 7,372,800 logical color-store bytes plus the same number
each for resolve reads and writes. No previous attachment contents are loaded.
These are format and pass calculations. Physical traffic depends on Apple GPU
tile storage and compression. Keep one queue and reuse the two generations
after completion. Their color lifetimes overlap through resolve. A fused direct
drawable path would remove the intermediate color required by paired diagnostic
readbacks. The comparison establishes no benefit for aliasing, memoryless depth,
pass fusion or extra queues. Keep those decisions pending counter measurements.

Run `swift test --filter testScheduledResizePressureAndResolveRecovery` to hold
a submitted 64×64 frame while admitting 96×96, reject a third generation,
then retry after completion. Sixteen cycles peaked at the measured two-generation
limit of 196,608 bytes and finished at zero. The caller owns resolve destinations
outside that reservation.

#### Historical comparisons before scheduled resolve

Three historical fallback-lighting release invocations on an Apple M1 Max with macOS 27.0.1 passed exact image and per-view submission checks. Across those runs, direct → graph GPU p50 ranges stayed close, but p95 remained highly noisy and the graph path showed no measured performance advantage. Cells below show min–max across invocations for direct / graph (ms).

| Total inputs | CPU encode p50 | GPU p50 | GPU p95 | Serial wall p50 |
| ---: | ---: | ---: | ---: | ---: |
| 64 | 0.0285–0.0292 / 0.0283–0.0304 | 0.0733–0.0804 / 0.0743–0.0803 | 2.0511–3.2701 / 1.9428–2.9451 | 0.3626–0.3850 / 0.3576–0.3908 |
| 256 | 0.0372–0.0539 / 0.0371–0.0550 | 0.0757–0.0880 / 0.0765–0.0880 | 1.8535–3.4667 / 1.9920–3.3185 | 0.3559–0.4723 / 0.3674–0.4688 |
| 1,024 | 0.0622–0.1210 / 0.0629–0.1164 | 0.0783–0.0980 / 0.0775–0.0991 | 2.4189–3.4534 / 1.8145–3.8156 | 0.3613–0.5825 / 0.3593–0.5690 |

Across two view target pairs, direct and graph textures both reported 15,990,784 allocated bytes; the graph path reported 14,745,600 logical bytes and uses a 33,554,432-byte budget per target set. The graph allocation rounds to the same reported size as direct allocation on this device. GPU p99 reached 4.87 ms and serial wall p95 reached 4.25 ms in these invocations. The cause of the tails is unknown. This is an offscreen synthetic comparison; it does not measure live resize hitches, visible cadence, authored content, sustained thermals or production performance.

An earlier configured-key release run on the same M1 Max passed exact direct/graph image equality for both views and all three instance tiers. This single run is reported separately from the historical fallback-lighting range:

| Total inputs | CPU encode p50 / p95 direct / graph (ms) | GPU p50 / p95 / p99 direct / graph (ms) | Serial wall p50 / p95 direct / graph (ms) |
| ---: | ---: | ---: | ---: |
| 64 | 0.0226 / 0.0393 · 0.0232 / 0.0375 | 0.1007 / 0.3725 / 0.3827 · 0.1013 / 0.1353 / 0.3809 | 0.3535 / 0.6504 · 0.3606 / 0.4661 |
| 256 | 0.0312 / 0.0375 · 0.0313 / 0.0412 | 0.0996 / 0.1204 / 0.3860 · 0.0996 / 0.1167 / 0.3826 | 0.3567 / 0.5141 · 0.3601 / 0.4800 |
| 1,024 | 0.0523 / 0.0611 · 0.0522 / 0.0630 | 0.0763 / 0.0897 / 0.1665 · 0.0774 / 0.0885 / 0.0955 | 0.3762 / 0.4598 · 0.3747 / 0.4700 |

The graph check reported 14,745,600 logical target bytes and 15,990,784 allocated bytes; its current/peak shared reservation was 15,990,784 / 15,990,784 bytes against a 67,108,864-byte limit. The Metal-backed resize-lifetime test also rendered with a resized generation while the prior command was in flight: both 147,456-byte generations remained charged while an old texture or pass descriptor was retained, then the reservation fell to 147,456 bytes after release. This validates bounded offscreen target ownership; the benchmark does not measure interactive window resize hitches.

`swift run -c release aegis-demo --metal4-diagnostic --scene-graph` compares the rigid snapshot graph on the ordinary queue and one optional Metal 4 queue. It reports offscreen pixel digests, submission and GPU times, heap use and fallback after a refusal. See [ADR 0291](Documentation/adr/0291-metal4-snapshot-graph.md) for the resize sequence, raw checkpoint bytes and mismatch control.

`swift run -c release aegis-demo --snapshot-lab` exercises the same graph target generation in the native host. The sample defers resized-generation allocation until prior submissions release their targets, then prints extent-to-ready time, synchronous allocation duration, and logical/heap bytes before blitting to the drawable. This is a diagnostic hook, not a cadence benchmark; a visible window and interactive resize have not yet been verified for this sample.

`swift run -c release aegis-benchmark --ibl-prefilter-report` compares a GPU64 reference, an eight-level 64×32 prefilter atlas plus 64×64 BRDF lookup, a continuous split-sum control, and two CPU GGX integrals on 36 fixed HDR fixture/view/material cases. The independent hemisphere formulation samples uniform polar angle and azimuth with the matching solid-angle weight; it checks 524,288 versus 2,097,152 samples and selectively refines failed cases to 8,388,608. On an M1 Max run on 2026-11-30, both CPU formulations converged and agreed in all 36 cases. The atlas failed 13/36 quality checks, the continuous split sum failed 8/36, and GPU64 failed 4/36. GPU p50/p95 at 1280×720 was 2.612/2.654 ms for GPU64 and 0.049/0.051 ms for the atlas; at 3840×2160 it was 22.049/22.114 ms and 0.225/0.236 ms. The report returns success when the candidate quality gate fails; it fails for oracle disagreement, convergence, normal-parity, or execution errors. A direct release-binary run of the full opt-in report took 4.47 s wall time (3.27 s user CPU, 0.13 s system) on the same M1 Max. This is offline validation cost; the CPU oracle is not part of the engine runtime. See [ADR 0018](Documentation/adr/0018-prefiltered-probe-evaluation.md).

On 2026-11-30, a single release run before and a single run after adding render-graph pass-order checks used `aegis-benchmark 1280 720 120` on an Apple M1 Max, direct SDR, legacy camera. GPU p50/p95/p99/max changed from 0.18/0.56/0.78/5.09 ms to 0.12/0.14/0.41/0.53 ms; CPU submission plus GPU wait changed from 0.45/0.89/1.42/5.62 ms to 0.38/0.50/0.68/0.85 ms. Each run reported 0/120 samples over 33.33 ms and a nonempty, view-dependent readback. Because this is one serial run per source snapshot and the tail changed substantially, it cannot resolve the small CPU overhead or establish a graph performance gain; treat it as a successful functional smoke only. The graph plan is compiled once at renderer creation and checks at most three pass starts per frame.

`aegis-benchmark --material-check` also times the same static synthetic geometry at 1280×720 with scalar/base-texture material and with metallic–roughness plus normal maps, including one-pixel and 256×256 map sets. Each path has 10 warmups and 120 measured submissions, reporting GPU time and CPU submission plus GPU wait. Material inputs and shader work differ deliberately; one-time mip preparation is outside those timings. The test does not measure presentation, a production scene, memory pressure or thermals.

`aegis-benchmark --frontage-check` compares the same 1280×720 synthetic view with one mapped frontage off and on, alternating 10 warmup and 120 measured pairs. It reports GPU and CPU command-creation-plus-encode p50/p95; uploads and mip preparation are outside the measurement. The selected solid shell adds at most two draw calls, plus 10,920 logical bytes for the two 32×32 fixture mip chains before driver overhead. This is an offscreen comparison, not a presentation or production-scene result.

`aegis-benchmark --room-frontage-check` repeats the comparison on a synthetic room at 1280×720 with 10 warmup and 120 alternating measured pairs. The current room frontage has at most three selected parts in two runs, adding at most four camera draw calls; shadow geometry is unchanged. The timing uses two one-pixel maps and excludes their upload. The reference also checks both sides of the street, entry and exit, a visible through-door marker, culling, shadows, local light and HDR. On an M1 Max release run on 2026-11-29, GPU p50/p95 was 0.1526/0.1653 → 0.1571/0.1657 ms and CPU command-plus-encode p50/p95 was 0.0109/0.0153 → 0.0122/0.0166 ms. This short offscreen comparison is not an interactive or game workload.

`aegis-benchmark --shadow-check` compares the same synthetic scene with its optional 512×512 directional depth pass off, hard, and filtered at 1280×720, with 10 warmups and 120 measured submissions per path. It also alternates the order of hard and filtered submissions for 10 warmup and 120 measured pairs to reduce run-order bias. It reports GPU time and CPU submission plus GPU wait; one fixed shadow texture adds 1 MiB of logical depth storage before driver overhead, and the paired test holds one map per renderer. This does not measure cascades, presentation or production workload.

`aegis-benchmark --environment-check` compares the same synthetic mapped swatch at 1280×720 with the analytic environment off and on, with 10 warmups and 120 measured submissions per path. This serial offscreen test does not measure display cadence, image-probe filtering, production workload or thermal behavior.

`aegis-benchmark --visibility-check` compares full and CPU-frustum-culled static instances in synthetic mostly offscreen and mostly visible streets at 1280×720. It alternates order for 10 warmup pairs and 120 measured pairs and reports instance counts, draw calls, CPU command creation and encode, GPU time and CPU submission plus GPU wait. The visibility scan and additional draws may outweigh the vertex work saved. Shadow-caster safety is checked separately, and timings do not represent GPU culling, presentation or a production scene.

`aegis-benchmark --motion-check` compares the same synthetic street at 1280×720 with the extra serial static-motion pass off and on, alternating order for 10 warmup and 120 measured pairs. It reports CPU command creation and encode, GPU time and CPU submission plus GPU wait. The diagnostic adds RGBA32Float and depth32Float targets (18,432,000 logical bytes at that size before driver overhead) and another geometry pass. This is not a temporal reconstruction or presentation benchmark.

`aegis-benchmark --history-check` compares motion-only and depth/identity validation on the same 1280×720 synthetic street using 10 warmup and 120 alternating measured pairs. The history option uses 25,804,800 logical texture bytes at that size, 7,372,800 more than motion-only, before driver overhead. It adds per-pixel identity and depth reads; results do not measure temporal reconstruction or presentation.

`aegis-benchmark --subpixel-history-check` compares strict and subpixel geometric eligibility on the same synthetic 1280×720 scene, alternating 10 warmup and 120 measured pairs. Both modes use 28 logical bytes per pixel of diagnostic textures before driver overhead. The subpixel policy reads a 4×4 identity footprint and four depth samples instead of the strict policy's 3×3 identities and one depth sample; it also calculates previous camera position once per frame. On an M1 Max release run on 2026-11-29, strict → subpixel GPU p50/p95 was 0.2488/0.2555 → 0.3102/0.3720 ms; CPU command-plus-encode was 0.0204/0.0322 → 0.0204/0.0390 ms. These short offscreen diagnostic timings are not temporal resolve or presentation measurements.

`aegis-benchmark --jitter-reference-check` is a separate analytic-plane experiment, not a StreetRenderer benchmark. In an M1 Max release run on 2026-11-29, its two previously unseen checker patterns and one additional stripe pattern had center-sample → jittered-history RMS error of 0.286692 → 0.115648, 0.284824 → 0.126984 and 0.208562 → 0.115531, respectively. Each used 307,520 measured pixels over 20 half-pixel-pan frames; history contributed to all of those and changed 169,920, 166,415 and 103,292 outputs respectively. The 128×128 quality render and resolved output use an analytic box-integral reference, with no texture mip selection. These synthetic results do not establish improvement in the street renderer.

For the same synthetic computation at 1280×720 internal and resolved-output size, 10 warmup and 120 alternating pairs measured no-history → candidate GPU p50/p95 of 0.1289/0.1758 → 0.8311/1.5327 ms, CPU encode of 0.0075/0.0111 → 0.0075/0.0110 ms, and CPU plus wait of 0.3949/0.5978 → 1.1415/1.7579 ms. Both harnesses allocate the same four texture slots; three history slots alone represent 38,707,200 logical bytes per harness at that size. Including targets and shared readbacks, each harness allocates 94,003,200 logical bytes before driver overhead, and both are resident. This serial offscreen computation has no displayed output and says nothing about 4K presentation or production TAA; see [the experiment](Documentation/adr/0013-analytic-jitter-reference.md).

`aegis-benchmark --rigid-motion-check` times a separate car-only reference pass on the same 1280×720 offscreen synthetic scene with 10 warmup and 120 rotating triples. On an M1 Max release run on 2026-11-29, empty → strict → subpixel pass GPU p50/p95 was 0.0149/0.0227 → 0.0504/0.0686 → 0.0545/0.0754 ms; CPU command-plus-encode was 0.0082/0.0112 → 0.0092/0.0126 → 0.0092/0.0132 ms. The preceding main scene plus static diagnostic GPU p50/p95 was 0.1097/0.1277 → 0.1098/0.1376 → 0.1090/0.1299 ms. The empty pass draws no car in the reference pass, but all three preceding scene renders contain the same moving car. At this size the car pass adds 22,118,400 logical texture bytes beyond main depth and the motion-only static diagnostic; each of three resident harnesses reserves 71,884,800 logical bytes including readbacks, before driver overhead and scene resources. These short serial measurements include no display, color-history resolve, or production object motion; see [the reference](Documentation/adr/0015-rigid-motion-reference.md).

`aegis-benchmark --metalfx-pilot` separately encodes a 640×360 synthetic street and fixed car to 1280×720. On an M1 Max release run on 2026-11-29, 10 warmup plus 60 serial measured frames gave MetalFX-only GPU p50/p95 of 1.0334/1.4979 ms and an additional guarded fallback pass of 0.1166/0.1740 ms. Main rendering plus static diagnostic was 0.1292/0.2042 ms, the car pass 0.0598/0.0923 ms, and motion composition plus bilinear 0.0471/0.0772 ms. The final quality frame used current-only fallback for 234,512 of 921,600 output pixels. Per-harness application-owned textures and readbacks are 76,538,880 logical bytes at this size, excluding opaque MetalFX allocations, CPU copies and driver overhead; reference and comparison harnesses coexist. These short offscreen timings do not establish displayed cadence or 4K performance; see [the pilot](Documentation/adr/0016-metalfx-offscreen-pilot.md).

`aegis-benchmark --street-temporal-check` compares jitter-only with one validated previous raw sample on the actual synthetic textured street renderer. In an M1 Max release run on 2026-11-29, linear RGB RMS error against a same-resolution 16×16 shifted-render reference was 0.029418 → 0.021042 over 49,260 front training samples, 0.032576 → 0.019795 over 49,260 samples of the original front holdout, and 0.028967 → 0.018786 over 45,573 oblique holdout samples. History was used for all eligible samples and changed 49,009, 49,046 and 45,330 colors respectively. Mean motion-compensated error change was 0.029296 → 0.021249, 0.031125 → 0.016913 and 0.026729 → 0.013916. At tested frames, reference 4×4 → 8×8 RMS differences were 0.000725–0.001070 and 8×8 → 16×16 differences were 0.000173–0.000196. The quality render and output were 128×128; the reference uses the same size, material, mip chain and implicit sampler, evaluated at each shift.

At 1280×720 internal and resolved-output size, with 10 warmup and 120 alternating pairs, jitter-only → history GPU p50/p95 was 0.3606/1.0765 → 0.4560/0.7457 ms, CPU command-plus-encode was 0.0270/0.0377 → 0.0302/0.0492 ms, and CPU plus wait was 0.6139/1.3992 → 0.7208/1.1208 ms. Each harness allocates 86,630,400 logical bytes including its static-history diagnostic and readbacks, before driver overhead and scene resources; both are resident. The jitter-only path does not copy prior color, though both harnesses allocate the same targets. The short serial timings are noisy and have no displayed output. They do not establish production temporal quality or 4K/60; see [the street experiment](Documentation/adr/0014-street-temporal-reference.md).

For presentation intervals obtained from an independently validated capture, normalize the data to an ASCII text file with one nonnegative decimal interval in milliseconds per LF-separated line (no header). Run `python3 Scripts/analyze-frame-intervals.py intervals.txt --fps 120` with the target FPS for that capture (an integer from 30 to 120; default 60). The tool accepts at most 100,000 intervals and 1 MiB; it reports nearest-rank p50/p95/p99 and maximum, intervals strictly over 1000/target FPS ms, and sampled average cadence (interval count divided by their total duration). A count over 1.5 times the target budget is a larger-gap diagnostic, not a pass/fail threshold. Percentiles and cadence are rounded for display; counts use parsed values before display rounding. The sampled average describes only supplied intervals, not the whole run; missing or excluded intervals can bias it. The tool does not detect changing targets: analyze constant-target intervals separately and retain the target-change timeline. It does not capture frames, parse Metal HUD output, verify timestamps or provenance, measure GPU time, memory or thermals, or establish that a run is representative. Retain the raw capture and record how it was converted alongside the run context.

The engine lab can optionally record drawable presentation intervals: `swift run -c release aegis-demo --record-presentation intervals.txt`. Close the window normally to write a new file; an existing file is never overwritten. This records at most 10,000 submitted drawables—about 2 minutes 47 seconds at 60 submissions per second—and reports callbacks missing at finish, invalid timestamps, invalid pairs, and submissions beyond the limit. Use separate platform tooling for longer thermal studies; do not extrapolate from a capped capture. It also reports the pixel dimensions of successfully presented drawables as fixed, mixed, incomplete, or unavailable, alongside the requested cadence and screen maximum at capture end. Missing or invalid samples, missing dimensions, or exceeding the bound prevent a fixed-resolution classification. It does not bridge missing or invalid samples; non-increasing intervals and intervals over one hour are invalid pairs. An empty capture is not valid analyzer input. The recorder uses Metal presentation timestamps, not GPU execution times; the opt-in instrumentation itself can affect cadence. Abrupt termination may lose the capture. Record the summary and run context separately, and do not treat an incomplete or mixed-resolution capture as a fixed-resolution uninterrupted run.

For an offscreen before/after check, keep the same physical Mac, resolution, rendering path, camera mode and frame count. Older logs without a camera label are treated as legacy; opt-in continuity runs are labeled and cannot be compared with legacy logs. Capture one successful run per file, then run `python3 Scripts/compare-offscreen-benchmarks.py baseline.log candidate.log` (Python 3.8+). The comparison rejects mismatched workloads and reports absolute GPU and CPU-plus-GPU-wait deltas in milliseconds. It cannot check hardware identity beyond the reported GPU label, background load or temperature, and is not a display-performance gate.

The non-foreground diagnostic `swift run -c release aegis-demo --window-smoke` succeeds only after three callbacks with finite, positive presentation timestamps. On failure it reports a bounded snapshot of draw, resource, encoding, command-buffer and presentation stages, plus the active-display query and the window's associated-screen and occlusion state. A [zero presentation timestamp](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime) means the drawable was not presented or was dropped; it is never counted as a presented frame. A callback not yet observed by the probe at the snapshot may still arrive or may already be queued for main-actor processing. A screen association or active-display count does not prove that the probe window was visible, that the session was unlocked, or that the display presented its frames. The probe does not foreground the app or change display settings.

An M1 Max release-build synthetic frontage check at 1280×720 on 2026-11-29 reported off → on GPU p50/p95 0.1639/0.5765 → 0.1668/0.3509 ms and CPU command-plus-encode 0.0105/0.0135 → 0.0111/0.0146 ms, with 10 warmup and 120 alternating pairs. The order was interleaved; p95 varies with system load, and this single short run is not a production or display-rate estimate.

## Static geometry density

Run `swift run -c release aegis-benchmark --static-density-report` for a fixed-camera comparison of 8, 32, and 64 buildings in the same 96×128 m synthetic street. Each tier adds to the preceding set of buildings without moving the existing ones. The actor snapshot, viewport aspect, light and material configuration are fixed. A 640×360 untimed check verifies identical camera matrices, changed rendered pixels as density increases, and byte-identical captures with the existing CPU frustum path on and off. The measured draws use the default submission path.

The timing run rotates tier order for 12 warmups and 120 measured samples per tier at 1280×720 and 3840×2160. It records CPU time inside renderer encode, GPU execution from command-buffer timestamps, and serial completion wall time. Timing uses RGBA16Float color and depth32Float with no readback or tone map. Three sets of targets are held at each resolution, capped at 320 MiB logical storage and one eighth of the device working-set recommendation when available. At 4K each set consumes 99,532,800 logical texture bytes before alignment.

With `--evidence-dir EXISTING_DIR`, the report saves `static-density.json` with timings, counts, fixture checks, and allocation snapshots. Each tier records the logical target size and Metal's reported color and depth allocation sizes. The device-wide allocation snapshots capture renderer setup, target allocation, and the post-warmup and post-run states. Setup deltas can include driver state and pipeline caches, and a zero delta can reflect allocation granularity or reuse. [Apple's resource allocation size](https://developer.apple.com/documentation/metal/mtlresource/allocatedsize) and [device allocation total](https://developer.apple.com/documentation/metal/mtldevice/currentallocatedsize).

The sweep measures the joint cost of submitting and shading this synthetic static geometry, including the existing camera clearance code. Display refresh, frame pacing, simulator activity, sustained thermal behavior, and production renderer throughput require separate measurements on a representative authored route.

In two release runs on an M1 Max with 32 GiB unified memory, the three tiers submitted 218, 698, and 1,338 static instances. The separate frustum control retained 209, 649, and 1,275 respectively. Median GPU times agreed closely across runs. The table shows p50 ranges across those runs.

| Buildings | 720p CPU encode | 720p GPU | 4K CPU encode | 4K GPU |
| --- | ---: | ---: | ---: | ---: |
| 8 | 0.0082–0.0085 ms | 0.0769–0.0773 ms | 0.0085–0.0088 ms | 0.2507–0.2521 ms |
| 32 | 0.0082–0.0086 ms | 0.0819–0.0837 ms | 0.0085–0.0090 ms | 0.2741–0.2754 ms |
| 64 | 0.0083–0.0085 ms | 0.0918–0.0925 ms | 0.0085–0.0090 ms | 0.3036–0.3050 ms |

Metal reported 11,599,872 target bytes per tier at 720p and 101,318,656 at 4K in both runs. Renderer setup deltas were 0, 49,152, and 65,536 bytes. The device-wide allocation total was equal at the post-warmup and post-run snapshots for each resolution. The 720p GPU p95 at the dense tier ranged from 0.0996 to 0.2097 ms, so retain the full output when comparing timing tails.

## Streamed sector route

Run `swift run -c release aegis-demo --streamed-sector-route-report` on a Mac
with Metal. The report drives the bundled file-backed route with scripted
input and requires byte-identical reset at 128 × 128. It separates CPU
update times by whether an upload, eviction or neither happened during
the update. Load-settlement wall time includes request handling and
waiting for the asynchronous loader. GPU command times include rendering
and copying each checkpoint image. Each completed render row carries a
`routeFrameId` from the scripted input step, including idle settlement and
reset steps, and the SHA-256 of its completed BGRA8 readback. Resource-only
rows carry neither field. The synthetic route report exercises these identities
across two runs in the local Metal checks.

Every rendered checkpoint records the sorted `installedMeshHandles` from
the live residency table and its logical mesh charge. The local check
verifies actual handle changes at admission, eviction and reset across both
runs. It rejects an evicted handle reported at the goal even when the mesh
count is correct. The report samples process footprint and Metal's device
allocation counter before renderer creation, at each checkpoint, and in
`afterTeardown` once both the mesh stream and renderer have been released.
That sample refers to the final render via `afterRouteFrameId`. Keep both
counters separate because they can overlap on unified memory. Their values
are aggregate diagnostics. This serial offscreen report has no presentation
intervals or steady-state thermal sampling.

To check the report schema and deterministic counts alongside the CLI tests,
run `python3 Scripts/test-demo-arguments.py /path/to/aegis-demo --with-metal`.

One M1 Max release run measured median CPU update times of 0.0015 ms
without a mutation and 0.0766 ms with an upload, over 179 and three
updates respectively. Four load-settlement observations had a median of
0.239 ms. The process footprint was 4.11 MiB before renderer creation and
13.78–13.84 MiB at the three captures. Metal reported 944 KiB at each
capture, with 560 logical bytes charged for the installed sample meshes.
The three GPU command times were 2.354, 0.066, and 0.123 ms in route order.
These are checkpoint observations for three tiny bundled packs.

## PBR Neutral resolve

Run `aegis-benchmark --pbr-neutral-check` to compare Reinhard and PBR Neutral
on the same fixed linear HDR input at 1280 × 720 and 3840 × 2160. Each size
uses 12 warmup pairs followed by 30 measured pairs with alternating order.
The timed passes only resolve into a shared SDR target. The scene draw,
readback and presentation are outside the timing.

In one M1 Max release run, median resolve GPU time was 0.063 → 0.139 ms
at 720p and 0.263 → 0.890 ms at 4K. The p95 was 0.067 → 0.473 ms and
0.276 → 1.089 ms, respectively. The operators use the same target set at
each resolution, with 18,432,000 and 165,888,000 logical bytes for color,
depth and readback allocations. These observations cover offscreen resolve
cost, separate from render or display frame time.

`aegis-benchmark --exposure-meter-check` also verifies metering and adaptation
at 1280 × 720 with uniform linear luminance fields. In an M1 Max release run,
the dim field reached +2 stops and the bright field reached −2, resolving
both to sRGB code 105. The black field held the last exposure. The median
and p95 for the combined meter and resolve were 0.132 and 0.199 ms over
54 serial commands. The data buffer is 1 KiB. This fixture measures neither
isolated meter cost nor moving-scene behavior.

`aegis-demo --exposure-transition-check` compares fixed and automatic
neutral exposure on the same 128 × 128 HDR scenes through the native
pass encoder. It alternates the order of 440 serial draw pairs through
two camera traversals and three stationary holds. Timing includes scene
render, tone map and, in the automatic path, the meter. It excludes the
checkpoint readbacks. The exposure controller uses a scripted 1/30 s
step independently of wall time. The report includes the average
8 × 8 center sRGB code at each checkpoint and the greatest exposure
step in each direction.

In one M1 Max release run, the dark and bright steady views differed by
172.17 sRGB code values with fixed exposure and 4.85 with metering. The
first outbound endpoint remained bright at code 207.38 before settling
to 102.15. The return endpoint initially read 7 and later settled to the
original dark-view code of 107. The largest changes were 0.0667 stops
brighter and 0.1333 stops darker per scripted step. Reset was byte-identical.
GPU p50/p95 was 0.0785/2.537 ms for fixed and 0.1085/2.433 ms for metered.
The transient brightness and wide timing tails are part of this synthetic
result. Visible gameplay and production adaptation quality remain open.

### View-dependent specular probe experiment

`swift run -c release aegis-benchmark --ibl-directional-report` compares the GPU64 and prefiltered paths with a view-dependent analytic-probe MIS candidate. The 84 offscreen quality cases cover previous and held-out views/materials, four rotated normals, and a held-out two-lobe probe. The independent CPU hemisphere oracle converged and agreed with the half-vector CPU oracle in 84/84 cases (11 refined to 8,388,608 samples); MIS passed its 0.02 absolute / 5% relative threshold in 84/84. The candidate uses 32 samples per proposal and selectively 48 for polished, closely aligned lobes. On the final oracle-gated Apple M1 Max run, the isolated 3840×2160 MIS GPU pass measured p50/p95 of 14.648/15.747 ms. This alone nearly fills a 16.67 ms 60 FPS GPU frame budget. It is a single offscreen pass over analytic fixtures, not a whole-frame, arbitrary-HDR, or 4K/60 performance result, and remains benchmark-only pending a broader probe representation, combined-scene headroom, moving-view checks, and native visual inspection. See [ADR 0018](Documentation/adr/0018-prefiltered-probe-evaluation.md).

### Arbitrary-HDR specular MIS reference

`swift run -c release aegis-benchmark --ibl-hdr-importance-report` evaluates a CPU-only Walker alias environment proposal against an independent outgoing-hemisphere integral. Three synthetic 64×32 maps cover a city dusk, bright gallery panels, and a uniform calibration control across 96 map/view/material cases. Eight deterministic Cranley–Patterson shifts per case passed the 0.02 linear / 5% per-channel quality gate at 1,024 samples per proposal (0/768 misses). At 512 samples, three of 768 shifted sequences miss; at 256, seven miss; at 64, 63 miss. The maps and alias tables use 49,152 and 98,304 logical bytes respectively. This is offline CPU quality evidence only: it has no GPU implementation, authored HDR input, or runtime timing, and 1,024 samples per proposal is not a runtime budget. See [ADR 0072](Documentation/adr/0072-arbitrary-hdr-specular-mis-reference.md).

### Held-out arbitrary-HDR smooth-metal gate

Run `python3 Scripts/test-ibl-hdr-heldout.py "$(swift build -c release --show-bin-path)/aegis-benchmark"` to validate the frozen two-map synthetic fixture set, its SHA-256 fingerprints, all 48 map/view/roughness cases, the independently converged Double hemisphere references (recomputed from the serialized oracle tiers), and candidate errors recomputed from every serialized shifted radiance. The quality tolerance is `abs(error) <= max(0.01 linear, 3% of reference)` per channel. The final `2048×4096` quadrature tier converged against the preceding tier on all 48 cases. Both samplers use matched shifted GGX coordinates and the same environment-alias proposal.

Miss counts aggregate all eight deterministic sequence shifts (384 candidate results per row). The error statistics below are for the first deterministic shift in each case (48 results per row).

| Candidate | Samples per proposal | Shifted misses / 384 | First-shift mean max-channel absolute error | First-shift maximum absolute error | First-shift maximum relative error |
| --- | ---: | ---: | ---: | ---: | ---: |
| NDF-GGX MIS | 512 | 23 | 0.00899 | 0.20507 | 16.10% |
| Visible-normal GGX MIS | 512 | 15 | 0.00599 | 0.16294 | 19.72% |
| NDF-GGX MIS | 1,024 | 15 | 0.00430 | 0.04837 | 15.81% |
| Visible-normal GGX MIS | 1,024 | 9 | 0.00389 | 0.03843 | 8.19% |

Both original methods missed the numerical gate at 1,024 samples per proposal. The later [filtered product sampler](Documentation/adr/0287-bilinear-specular-sampling.md) passed the regression matrices on M1 Max. See [the fixed-camera storefront](Documentation/adr/0288-planar-specular-response.md) for the opt-in runtime grid and paired image measurements. The per-channel error threshold is stricter than the older 96-case reference. On this host the oracle ran in 25.14 seconds; aggregate candidate evaluation over 48 cases and eight shifts took 153.01 ms for NDF and 176.19 ms for visible-normal MIS at 1,024 samples per proposal. Those are CPU benchmark totals, not frame timings.

The optional physical Metal probe ran on an Apple M1 Max using 320×180 outputs, one warmup and seven timed dispatches. Each output evaluates two proposals over 64 or 512 precomputed samples per proposal. Times below are median GPU milliseconds with the measured min–max range:

| Synthetic map | Samples per proposal | NDF-GGX MIS | Visible-normal MIS |
| --- | ---: | ---: | ---: |
| Sun slit | 64 | 0.907 (0.725–1.803) | 0.561 (0.545–0.563) |
| Sun slit | 512 | 4.284 (4.281–5.889) | 4.284 (4.279–4.439) |
| Gallery panels | 64 | 0.541 (0.539–0.554) | 0.540 (0.539–0.554) |
| Gallery panels | 512 | 4.251 (4.242–4.796) | 4.247 (4.238–4.370) |

GPU output matched the Double CPU candidate within `6.39e-5` maximum absolute error and `0.030%` maximum relative error across the profile set. This is a compute-evaluation measurement only: directions and environment PDFs are generated on the CPU and uploaded; timings exclude GPU proposal generation, alias construction and PDF calculation, upload, render-graph/scene work, temporal processing, and display. Among the seven timed samples, the 512-sample NDF sun-slit run had a 5.89 ms maximum, while the visible-normal run reached 4.44 ms. These single-run timings remain preliminary and are not a full IBL cost or frame-budget result. No authored HDR input, reference scene transitions, or native renderer lighting was tested. [Held-out synthetic maps and per-case errors](Documentation/development/heldout-hdr-specular-reference.svg). See [ADR 0091](Documentation/adr/0091-held-out-hdr-specular-gate.md).

### Static-mesh runtime format

Run `swift run -c release aegis-benchmark --static-mesh-format-check` to compare runtime decoding of the same V5 mesh through JSON and Binary Runtime Container V2. The deterministic matched fixture has 1,024 vertices, 1,922 triangles, one 128×128 sRGB base-color map, and one 128×128 linear metallic–roughness map. Each invocation performs 8 warmups and 80 serial decodes per format with alternating order; the report checks decoded `SceneMesh` equality and prints package bytes plus CPU p50/p95. One release run on an Apple ARM64 Mac with macOS 27.0.1 and Swift 6.4 reported JSON size 314,647 bytes versus 191,992 binary bytes (39.0% smaller), with JSON decode p50/p95 of 5.760/5.947 ms and binary V2 decode p50/p95 of 0.521/0.538 ms. The same run decoded a 4,255,208-byte V2 pack containing one 1,024×1,024 RGBA8 base-color map at p50/p95 of 10.824/11.019 ms after 8 warmups and across 80 serial samples. These are single-run synthetic CPU measurements, not a production asset latency baseline. The measurements exclude glTF import, GPU upload, mip generation, physical texture residency, rendering, and authored production assets, and they do not prove whole-game performance.

### Generic scene camera-frustum culling

Run `swift run --disable-sandbox -c release aegis-benchmark --scene-snapshot-culling-report` on a Metal device to compare full submission with opt-in per-view CPU frustum culling. The matched 1280×720 fixture uses two views, 512-triangle meshes, and 1,024, 4,096, and 16,384 total instances across a mostly offscreen grid. Each tier checks exact byte-for-byte image equality, red/green layer isolation, stable visible counts, and one draw call per view. Five warmup pairs and 30 measured pairs alternate path order. CPU encode includes the frustum scan; GPU and serial wall timing cover both view submissions.

Three release runs on an Apple M1 Max with macOS 27.0.1 all passed image and submission checks. Values below show the range of p50 results across those runs; the table lists full path followed by culling path:

| Total inputs | Visible per view, full → culled | CPU encode p50 ms, full → culled | GPU p50 ms, full → culled | Serial wall p50 ms, full → culled |
| ---: | :---: | :---: | :---: | :---: |
| 1,024 | 512 → 18 | 0.0608–0.0644 → 0.0828–0.0858 | 0.1619–0.1661 → 0.0971–0.1003 | 0.4674–0.5208 → 0.4144–0.4267 |
| 4,096 | 2,048 → 84 | 0.1850–0.2013 → 0.2753–0.2913 | 0.5376–0.7025 → 0.1140–0.1436 | 1.0025–1.1432 → 0.6592–0.6710 |
| 16,384 | 8,192 → 364 | 0.6843–0.7836 → 1.0056–1.1382 | 0.9920–2.0259 → 0.1646–0.3077 | 1.9535–3.0653 → 1.4362–1.6690 |

The fixture shows a consistent p50 GPU and serial-wall reduction while CPU encode rises as it scans more instances. Timing tails were unstable: at 16,384 inputs the culling path's GPU p95 ranged from 0.1773 to 4.4126 ms across the three runs, and serial-wall p95 ranged from 1.6185 to 5.8216 ms. This is a synthetic mostly-offscreen workload with repeated planar geometry, not a production asset or frame. Keep culling opt-in until representative consumer scenes confirm the CPU/GPU tradeoff and frame-time tails. It does not implement occlusion, a spatial hierarchy, GPU visibility, or visible native presentation. See [ADR 0074](Documentation/adr/0074-opt-in-generic-scene-frustum-culling.md).
