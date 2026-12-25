# Testing

## Pull request verification

GitHub Actions runs one Ubuntu 24.04 job when a pull request opens,
reopens or receives new commits. A push alone does not start a run.
Run the same checks locally
with `bash Scripts/verify-portable.sh`. They require Python 3, Bash, Git
and SwiftPM 6 for package manifest inspection. They cover repository and
dependency policy, versioning, ownership, pins, qualification reports and
portable regression fixtures. The hosted result covers only those checks.

## Native checks on a local Mac

Use a trusted checkout with Xcode, Swift 6, the Metal toolchain and a Metal
device. Review code before running it locally. GitHub never dispatches
work to the developer's Mac. From the repository root run

    python3 -B Scripts/verify-macos.py

The command runs three required phases in order and stops on failure.
Each has a 25-minute deadline. To diagnose one phase, append
`--phase tests`, `--phase release` or `--phase sanitizer`. Keep logs with
the tested commit, toolchain and any skips. The command checks for a clean checkout
and unchanged HEAD before and after each phase. For edits in progress,
run the targeted commands below. The candidate consumer builds
an archive of HEAD, so uncommitted engine edits cannot enter its build.
SwiftPM needs its dependency cache or access to the pinned repositories.

- **Tests** cover Swift, Jolt registration, packaging regressions, parser
  corpus, the pinned sample and PNG comparisons.
- **Release** builds the products once and runs the offscreen Metal,
  shader, Jolt admission, save, asset and consumer checks.
- **Sanitizer** runs AddressSanitizer on Core, assets and physics in a
  separate SwiftPM build directory. An unavailable sanitizer fails the phase.

These phases do not launch an interactive sample. Keep interactive,
physical presentation and performance results separate.

## Individual checks and interactive commands

On Apple Silicon, use Xcode with Swift 6 and run:

    swift test
    swift build -c release
    python3 Scripts/test-demo-arguments.py "$(swift build -c release --show-bin-path)/aegis-demo"
    python3 Scripts/test-compare-offscreen-benchmarks.py
    python3 Scripts/test-analyze-frame-intervals.py
    python3 Scripts/test-physical-mac-frame-ledger.py
    python3 Scripts/test-report-physical-mac-captures.py
    swift run -c release aegis-benchmark --scene-environment-check
    swift run -c release aegis-demo --snapshot-interaction-check
    swift run -c release aegis-demo --snapshot-interaction-metal-check
    swift run -c release aegis-benchmark --scene-snapshot-culling-report
    bin="$(swift build -c release --show-bin-path)"
    python3 Scripts/test-metal-bundle-recovery.py "$bin/aegis-benchmark" --demo "$bin/aegis-demo"
    swift run -c release aegis-demo --adaptive-report
    swift run -c release aegis-benchmark 3840 2160 240
    swift run -c release aegis-demo --window-smoke
    swift run -c release aegis-demo

The [snapshot interaction lab](Documentation/development/interaction-lab.md) documents controls, failure cases, matching visibility checks and the limits of the offscreen evidence.

Unit tests cover core behavior; security tests exercise bounded asset and scene-pack validation. The local Mac suite runs all SwiftPM tests, then separately instruments `AegisCoreTests` and `AegisPhysicsTests` for asset input paths and the Swift-to-C++ Jolt bridge. The Metal benchmark needs a real device; it is offscreen and does not establish frame pacing or visual correctness. In the native sample, test walking, vehicle entry and exit, goal feedback, replay, and focus loss.

Rendering allocation arithmetic is covered without a GPU. The repository does not yet have a general fuzzing harness or sanitizer configurations for non-macOS runners. Sustained performance, native visual review, and interactive checks remain hardware/manual gates and are not established by hosted CI.

The window smoke check needs an unlocked macOS desktop session. It opens a background AppKit window and requires three nonzero Metal drawable presentation timestamps in five seconds. The smoke check requests a fixed 60 FPS by default. Add `--fps 30` or `--fps 120` for another fixed request. Interactive street runs default to adaptive cadence. Compare `--adaptive-report` with the active screen and exercise screen changes, stalls and recovery separately from fixed captures. The reported request and the screen's advertised maximum are not measurements of presentation rate. The smoke does not validate input, visual quality, or sustained frame pacing; keep the interactive and offscreen checks separate.

The local release phase runs `aegis-benchmark --ibl-probe-check` to render the existing `Street.metal` environment-material function on four fixed HDR probes (forward, off-axis, multi-lobe, and constant) and three material swatches (dielectric, polished metal, and rough metal). Center-pixel image samples are compared with a 65,536-sample CPU integral; an 8,192-sample result checks oracle convergence. The baseline response, off-axis lobe falloff, roughness response, and constant-environment response are negative/consistency controls. This is a bounded synthetic shader and material-function check, not an authored-scene or production IBL qualification.

The local MetalFX check first runs `aegis-benchmark --metalfx-capability-check`, which verifies that the 640×360 and 384×216 pilot extents are accepted and that 400×200 is rejected, then checks the documented MetalFX temporal-scaler device capability and macOS 14.4 reactive-mask API availability. Only the explicit unsupported result skips the renderer pilot, and the local command reports the skip explicitly. When supported, the local command runs `aegis-benchmark --metalfx-pilot` and any construction or render failure fails the phase. The pilot checks stationary and moving static/car motion inputs, reactive classification, same-input camera-cut and resize parity against a freshly reset scaler, and a matched-input inverted-jitter control whose MetalFX output must differ from the requested-sign output. A CPU projection oracle validates motion vectors; a same-scene render at output resolution supplies a comparison reference for the moving sequence. The reference uses a different resolution and mip derivatives, so it is not ground truth. This synthetic experiment does not enable MetalFX in the engine, establish temporal color safety, qualify production rendering, or replace physical M1 runs.

The local LOD check runs the existing `aegis-benchmark --scene-snapshot-lod-report` command with the tested engine revision. It requires `TechniqueCatalog` to select the qualified LOD path, verifies that renderer submission counts report that path and its shared-buffer readback matches the full-detail reference, and emits a revision- and fixture-bound JSON evidence line per tier. Each packet also includes four ordered, uniquely identified frame submissions from the same synthetic scene, with completed-frame status, renderer-observed technique, submitted triangles, and matching pixel readback digests. The trace reuses one pair of color and depth targets; `MTLTexture.allocatedSize` is recorded as a target-pool observation, not as total GPU or process memory. The same packet records the selector being driven by an admitted `ResourceResidencyBudget` lease held through rendering, the over-budget full-detail fallback actually rendered with matching submissions and readback, and the recovered LOD path actually rendered after release and re-admission. A negative control rejects a claimed fallback with no renderer execution evidence. These are caller-estimated synthetic index bytes, not measured Metal or process memory. Other negative controls require an unqualified path to fall back, a selected/renderer mismatch to fail, and incomplete or mismatched repeated-frame evidence to fail. The synthetic fixture and Metal readbacks do not establish physical M1 qualification, authored-scene quality, display cadence, sustained thermals, or production performance. Run its evidence validator controls with `python3 Scripts/test-scene-snapshot-lod-technique-evidence.py --self-test`.

The local Swift tests also exercise graph target allocation pressure and teardown on a Metal device. `testGraphTargetResidencyPressureRejectsOvercommitAndRecoversAfterCleanup` samples the target heap's device-reported `allocatedByteCount`, keeps a target texture alive to verify its engine reservation remains charged, requires a larger allocation to be rejected without changing that charge, then drops the last texture reference and retries the original extent. The test checks the reservation returns to zero before and after the allocation cycle. The heap size is scoped to that target and device; it is not total process memory or a universal GPU memory budget.

`testTableBudgetBackpressurePreservesAdmittedMeshesAndAllowsRetry` fills the registered mesh table while the session overlap budget still has room. The table cap rejects the third handle and leaves the existing readback intact. Evicting one handle frees room to retry the same entry at the exact cap. The test checks that the retained mesh still renders the same pixels, the new mesh visibly renders, and the logical charges drain to zero. The reported bytes cover the registered table's logical mesh charges. Physical allocations and driver memory are outside that accounting.

`testSnapshotRendererRepeatedFramesCompleteWithOneResidentTarget` submits 24 serial offscreen frames through one graph target, waits for each command buffer to complete, and checks a nonempty synthetic mesh readback each time. It asserts the target reservation stays constant across the loop, then uses a retained texture as a cleanup control before requiring teardown to restore zero reserved bytes. The test logs its fixture ID, revision label, Metal device name, frame count, and per-target heap size. These are lifecycle observations and they do not establish physical-device frame time or system-wide memory behavior.

`testSnapshotRendererOverlappingFramesRetainAndRetireDistinctTargets` gates two submitted command buffers on a shared Metal event, gives each a different graph target and color fixture, and checks that the separate readback buffers still match their submissions after both complete. While gated, it requires the aggregate target budget to reject a third allocation and confirms both frame-owned targets stay retained. After signaling the event and waiting for both completions, it requires both target reservations to drain, allocates a fresh generation, and renders it successfully. The test logs the fixture ID, revision label, device, frame count, and per-target heap size; it makes no timing or system-wide memory claim.

To smoke-test the optional recorder without foregrounding a window, use `swift run -c release aegis-demo --window-smoke --record-presentation intervals.txt` with a new output path, then run the interval analyzer on that file. Check the summary for presented drawable dimensions and any incomplete or mixed-resolution capture. This short background capture tests the recording path only; it is not an interactive pacing baseline.

The physical-Mac frame-ledger producer is an offline JSONL-to-CSV joiner. Its synthetic regression suite invokes the same CLI used to turn route-frame render submissions and displayed callbacks into the v1 report ledgers. It does not collect native callbacks or establish physical performance; see [the event contract](Documentation/development/physical-mac-frame-ledger.md).

For the opt-in Blender-to-Metal two-cell test, follow the
[two-cell storefront benchmark](Documentation/development/two-cell-storefront.md).
It uses temporary files and background runs only. It is separate from SwiftPM
unit tests and the window smoke test.

## Offline asset regressions

After the release build, run the baseline synthetic asset-report fixture on a Mac with Metal access.

    bash Scripts/run-asset-regressions.sh "$(swift build -c release --show-bin-path)"

For the manual #27 matrix, run all three checks with the reviewed pair.
Missing paths or a different patch version fail this mode. The baseline
local run reports absent optional tools as skipped. Each fixture prints
its status and elapsed time. No downloads or user scenes are needed.

    BLENDER=/Applications/Blender.app/Contents/MacOS/Blender \
    USD_PYTHON=/Applications/Blender.app/Contents/Resources/5.3/python/bin/python3.13 \
    bash Scripts/run-asset-regressions.sh --matrix .build/release

For individual checks, set `BLENDER` to the Blender executable and `USD_PYTHON` to a Python executable that imports `pxr`. Use absolute paths. Either fixture can run independently of the other. The runner accepts Blender 5.3.x and OpenUSD 26.08. Blender 5.3.0 with its bundled Python 3.13.13 and OpenUSD 26.08 were exercised locally. Other versions fail the requested fixture before it runs.

The runner prints versions and elapsed time for each requested fixture. It reports a skip for each omitted tool path and exits with a failure if the benchmark or any requested fixture fails.

Check runner version dispatch without installing either tool:

    python3 Scripts/test-asset-regression-tool-versions.py

This regression uses stub executables. Its fixture calls deliberately fail with a message that they were not run, so these checks cover routing and refusal behavior without claiming tool qualification.

## Bounded rendering and data-layout comparisons

Use a release build for the benchmark and locality comparison. Run the
Metal checks on a host with the requested texture support.

    .build/release/aegis-benchmark 640 360 240 > before.log
    .build/release/aegis-benchmark 640 360 240 > after.log
    python3 Scripts/compare-offscreen-benchmarks.py before.log after.log --p95-noise-ms 0.10
    AEGIS_MEASURE_LOCALITY=1 swift test -c release -j 2 --filter DataLocalityTests
    AEGIS_TEST_BC1=1 swift test -j 2 --filter CompressedTextureTests
    python3 Scripts/test-asset-pipeline-report.py .build/release/aegis-benchmark
    AEGIS_MEASURE_MARKS=1 swift test -j 2 --filter SurfaceMarkTests
    AEGIS_TEST_MATERIAL_BINDING=1 swift test -j 2 --filter MaterialBindingTests
    AEGIS_MEASURE_CUTOUT=1 swift test -j 2 --filter 'StaticMaterialAlphaV1Tests|CutoutPassTests'
    python3 Scripts/test-scene-gpu-profile-regressions.py
    python3 Scripts/test-scene-gpu-profile.py .build/release/aegis-benchmark --engine-revision "$(git rev-parse HEAD)"

Choose the noise band from repeat controls before testing a candidate.
The example is for a synthetic comparison. Exit 1 means either p95 grew
beyond the supplied absolute band, 2 means invalid or mismatched inputs.
Omitting the flag retains reporting only. Metal command duration and host
submission plus wait do not report per-pass hardware counters.

The locality test checks 4,096 records with 100 alternating pairs after
eight warmups. Require exact positions and include packing time when
deciding whether to change layouts. The fixture counts its three owned
scratch buffers and queries their allocation sizes. The source stride is
a proxy for locality. Keep total scratch below 256 KiB and each p99 at
or below 10 ms. Refuse undersized budgets, then retry with a valid one.
Report packed-only timing separately. A 10% all-in p95 reduction is the
minimum for considering a layout change. No layout change is automatic.
The texture check uses authored two-level BC1 color, BC4 scalar and BC5 normal blocks
and RGBA fallbacks. Verify format support before upload. The test covers
endpoint selectors and a filtered midpoint, excluding a general encoder.
The asset report checks paired texture and pipeline reuse at fixed hashes
and retries at the exact logical charge in a new process. It measures
direct binding, with no argument buffer or command overlap claim.

For planar paint, clip a rectangle with `PlanarSurfaceMark.placement`
and place a caller-owned quad on a uniformly colored receiver. Use the
returned linear albedo, center and size only for the requested tick.
Keep the mark count and depth offset under caller control. One 128²
offscreen fixture checks 768 and 192 changed pixels at two and four
metres after foreground occlusion. A moving mark shifts half
a metre before clipping. Compare matched images with and without the
occluder. The difference counts hidden mark pixels, a geometric proxy. There is no arbitrary curved projection or hardware overdraw
measurement.

For the paired GPU profile use a fresh release build in a clean checkout.
Record the executable SHA-256 separately from HEAD. Each of three processes
renders the same 320 × 180 scene. Require identical device, image hashes,
target charges and teardown across repetitions. Read the CPU submit and
Metal command duration percentiles after five warmups and 30 submissions.
The positive control adds 32 lights. Its paired GPU p95 increase must have
a median above 0.10 ms. Exit 1 preserves an inconclusive control and exit
2 indicates invalid evidence. The control deliberately changes the output.
Use the separate matched log comparison for same-workload regressions.

To measure the scheduled opaque pass on devices with stage counters, add
`--stage-timings` to the paired GPU profile command. The benchmark retains
the original uninstrumented series. It then checks exact pixels against
each corresponding dry and 32-light image and records five warmups plus
30 samples per case with counters. Each run reports vertex, fragment and
instrumented command p50, p95 and p99 in milliseconds. Read
`opaquePairedP95DeltaMS` as the median of three loaded-minus-dry differences
for each metric. Compare with the original command control to see the
effect of sampling. Windows can overlap. Never add the stage times.

An unsupported device prints `scene.opaque stages=unsupported` in the raw
benchmark. Requesting counters in the paired report requires all samples
and returns 2 for unsupported or incomplete evidence. Rerun without
`--stage-timings` to collect only the command control. See
[ADR 0076](Documentation/adr/0076-serial-metal-render-pass-timestamps.md).
The synthetic, serial offscreen route cannot identify the cost of a
different consumer scene or establish physical frame delivery.

For indexed submission construct one immutable `MaterialTextureBindings`
per generation with 16 compatible textures. Keep it and the textures alive
until completion. If `bindIndexed` returns false use direct binding. For the
Tier 2 variant the fragment shader receives a texture array at IDs 0–15 in
buffer zero. Declare no other arguments there. The renderer does not switch
automatically. Compare 16 scissored draws with one indexed draw. The test
requires exact per-slot output across a held submission and replacement,
a four MiB resource budget excluding driver and pipeline state, and CPU
and GPU p95 below 33.34 ms each. This measures the combined change in
binding and draw count. It does not isolate the cost of a single bind.

### Reference-driven landscape authoring

For a prompt describing a realistic environment, see [the landscape brief
and optional daylight fit](Documentation/adr/0203-offline-landscape-brief.md).
The game provides the zone layout, reference pairs, licensed art and a
repeatable camera path. Run `python3 -B Scripts/test-cook-landscape.py` for
the recipe checks. Cook twice, compare the emitted source, then compile it
with `xcrun -sdk macosx metal -c Landscape.metal -o Landscape.air` and test the
bundled shader through the consuming renderer. Compare the disabled route
against its previous revision and repeat enabled views with identical inputs.
Keep content quality, display presentation and performance claims separate.

For seeded façade assembly, see [ADR 0204](Documentation/adr/0204-frontage-repeats.md).
