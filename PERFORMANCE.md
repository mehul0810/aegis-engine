# Performance

The goal is 4K output with a hardware-aware target in the 30–120 FPS range. The first reference gate remains sustained 60 FPS on an M1 Max with 32 GB unified memory (1000/60 ms, approximately 16.67 ms per presentation); this is not an achieved claim. Other hardware targets, display limits and acceptable tradeoffs need physical validation. Record native 4K and upscaled results separately; compare the same route, assets and settings. The interactive sample requests 60 FPS by default; `--fps 30` and `--fps 120` select other diagnostic requests. The host API defaults to 30 for existing consumers and accepts `.sixty` and `.oneTwenty` as opt-ins. Automatic hardware-aware selection is not implemented. The window reports its requested cadence separately from the screen's advertised maximum, or unavailable when no screen is associated. Neither is measured cadence or proof that 4K at that refresh is supported. Actual presentation depends on the display, system and workload. The sample uses a resizable window and does not set a 4K internal or output resolution. The offscreen benchmark retains its legacy 30 FPS counter for comparable historical logs; it is not a presentation gate.

Use the GPU benchmark as a repeatable offscreen smoke test. Measure p50/p95/p99, hitches, memory, and thermals in a visible, warmed native run before claiming playable performance. Record the commit, Mac model, toolchain, resolution, and workload for comparisons. See the [first-game gate](Documentation/development/first-game-gate.md).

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
and copying the three checkpoint images.

The report samples process physical footprint and Metal's device allocation
counter before renderer creation and at the start, goal and reset captures.
Keep these counters separate because they can overlap on unified memory.
The logical mesh charge follows the registered assets independently. This
serial offscreen report has no presentation intervals or steady-state
thermal sampling.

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
