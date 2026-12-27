# Physical Mac performance capture contract

Version 1 defines a bounded evidence bundle for separate, repeatable hardware baselines. The report script checks that three warmed captures use the same source build and deterministic route, then reports offscreen, newly rendered, and actually presented evidence independently.

## Check native 4K eligibility before capture

Run the release host against the intended display before reserving a capture window.

```sh
swift build -c release -j 2
directory=$(mktemp -d)
.build/release/aegis-demo --hardware-report > "$directory/hardware.json"
python3 Scripts/report-physical-mac-captures.py --preflight-m1-max-4k60 "$directory/hardware.json"
```

The read-only preflight applies the fixed native M1 Max hardware checks to
the reported active mode. Exit 2 identifies an incompatible or incomplete
report. Exit 0 means the report is eligible for capture. The performance
target remains unverified. The bundle validator still requires the actual
capture display ID, complete runs and the accepted thresholds below.

For a separate native `current_device` diagnostic, pass the intended drawable
width, height and cadence explicitly. For example, run
`python3 Scripts/report-physical-mac-captures.py --preflight-current-device hardware.json 1920 1080 60`.
This checks reported capacity only. Bind the actual display and drawable during
capture. A smaller target cannot satisfy either 4K reference tier.

The optional `aegis-demo --snapshot-route-check --4k-offscreen` control
can run even when the panel is too small. See the
[snapshot route](snapshot-route.md#native-resolution-offscreen-control)
for what it measures. Never use its timings as a physical frame ledger.

## Capture protocol

Use `current_device` for a native baseline on the available Mac. The named M1 profiles are independent targets. A missing active refresh reading prevents physical qualification even if a maximum refresh is advertised. The supplied streamed replay trace runs at 60 Hz. Other rates require a matching route and recorder.

Create one bundle per host profile. Each bundle contains `run-01`, `run-02`, and `run-03`. Use the same clean source revision, release binary, fixed-time input trace, scene settings, and display mode for all three runs. Warm up on that route for 60 seconds, then measure for 180 seconds. Set `capturedAtUTC` to the UTC wall-clock time when the fixed-time route begins, including warm-up. The runs must be in start-time order and each must begin at least 240 seconds after the previous run, or after its latest adaptive visual sample if that sample completed during the bounded post-window drain. Both ledger versions require a unique producer input SHA-256 per run; adaptive v2 additionally requires a unique capture UUID. These checks reject inconsistent declared windows and exact input-stream digest reuse without authenticating the producer or proving when a run occurred. Those durations define the capture protocol only; they are not performance pass thresholds.

Keep hardware identity, render mode, and game-footprint limits explicit. The
`hostProfile` identifies the physical machine; the evaluator `profileId` selects
the frozen target on that host:

| Evaluator profile ID | Host profile | Requested target | Required output | Render mode and memory scope |
| --- | --- | --- | --- | --- |
| `m1_max_32gb` | `m1_max_32gb` | 60 fresh FPS | 3840×2160 | Fixed native 3840×2160 internal pixels, v1 ledger |
| `m1_max_32gb_adaptive_4k60` | `m1_max_32gb` | 60 fresh FPS | 3840×2160 | Declared reconstruction with the frozen v2 internal tiers |
| `m1_max_32gb_8gib_game_footprint` | `m1_max_32gb` | 60 fresh FPS | 3840×2160 | Same adaptive target, with an 8 GiB game-process footprint ceiling |
| `base_m1_8gb` | `base_m1_8gb` | 30 fresh FPS | 3840×2160 | Reconstructed from a smaller, recorded internal size |
| `current_device` | `current_device` | 30, 60 or 120 FPS | Fixed native output, width 1–3840 and height 1–2160 | Equal internal and output dimensions, v1 physical ledger |

The `run.json` manifest remains schema v1. Its fixed-mode M1 Max reference is
still native 4K/60. Reconstructed M1 Max 4K/60 is admissible only with a v2
frame-ledger sidecar and a frozen profile that declares its reconstruction
method and accepted quality/resource budgets. V2 records the initial tier in
the manifest and each fresh frame's actual tier and extent in the ledger.
Fresh cadence counts distinct rendered frame IDs actually presented over the
measured interval; callback cadence remains diagnostic. Keep the native
reference, adaptive target, and separate process-footprint profile distinct.
The 8 GiB limit applies to game-process physical footprint on the M1 Max. It
does not emulate or qualify a physical 8 GB base M1.

The legacy M1 profiles require their specified GPU and unified memory, a display mode at least 3840×2160, and an active refresh rate that supports the target. For `current_device`, record the physical host model, GPU, macOS version, unified and physical memory, buffer and working-set facts, and a display ID, active dimensions and refresh that cover the declared target. The advertised maximum must also cover the requested cadence. Reject synthetic or virtual host declarations. The three runs must match in device, build, route, target and workload facts. Hardware declarations are not independently attested. `NativeHardwareReport` records the display's advertised maximum separately from the active mode refresh.

## Bundle files

Each run contains:

| File | Contents |
| --- | --- |
| `run.json` | Schema v1 run identity, target mode and capture-window display ID, source commit, build ID, executable SHA-256, toolchain, scene/settings fingerprint, route-trace path/hash, capture-window boundaries, presentation callback ledger, and representative pixel artifact paths. |
| `settings.json` | Canonical compact JSON of the scene and rendering settings. It records the content version, render mode, target cadence and dimensions, explicit quality options, and reconstruction settings. Its path and SHA-256 appear in `run.json`. |
| `hardware-report.json` | JSON from `aegis-demo --hardware-report`, captured on the physical host. Its display record includes a Core Graphics display ID that must match the capture window's screen ID in `run.json`. |
| `route.json` | Fixed-time input events for one 240-second route, including warm-up and measurement. The three run files must hash identically. |
| `rendered-frames.csv` | One row per newly rendered frame, with its timestamp, CPU and GPU time, internal/output dimensions, and decoded internal/output pixel SHA-256. Frame IDs start at 1 and are contiguous. These files are at the run root for a legacy pre-ledger capture, or inside the directory named by `frameLedgerPath`. |
| `presentations.csv` | One row per actual presented drawable, with a unique presentation ID, rendered frame ID, and monotonic timestamp. Re-presented frame IDs are reported. Its location follows `rendered-frames.csv`. |
| `frameLedgerPath/producer-evidence.json` | Optional v1 producer sidecar selected by `run.json.frameLedgerPath`. It binds the ledger's output hashes and counts to the run's build, hardware report, route, workload, target, clocks, and measured window. |
| `frameLedgerPath/route-frame-identities.csv` | When ledger mode is selected, per-render and per-presentation route-frame digests. The reporter checks their joins against the two ledger CSVs. |
| `offscreen.csv` | Separate offscreen CPU/GPU timing samples with their own elapsed clock. These never count as presented or newly rendered frames. Legacy pre-ledger captures require samples; in ledger mode the file may be absent or header-only when `offscreenSamples` is zero. |
| `resource-samples.csv` | Elapsed time, process physical footprint, Metal allocation, and a known thermal state (`nominal`, `fair`, `serious`, or `critical`). Samples must cover the measured window's start and finish with no gap over two seconds. |
| `resource-binding.json` | Required for physical adaptive qualification. Joins the resource CSV to the producer input and the first submitted frame in every occupied route second. |
| `pixels/internal.png`, `pixels/output.png` | Full, non-interlaced 8-bit RGBA PNG captures from the same identified rendered frame. The reporter decodes and validates chunks, dimensions, checksums, and pixels. |

The manifest shape is documented in [physical-mac-capture.schema.json](physical-mac-capture.schema.json). CSV column names and bounds are enforced by the report script. Bundle paths must remain relative, regular files; symlinks, missing fields, unknown frame references, mismatched route/build evidence, missing resources, and inconsistent pixel hashes are rejected.

Keep the route input identical across runs. Each fixed v1 ledger must declare a distinct `inputSha256` for its recorded event stream, which includes measured timings. Adaptive v2 uses distinct `captureId` values. If a ledger was copied, restore the original from that run or repeat the capture. These checks catch accidental reuse and cannot authenticate independent execution.

Ledger mode uses `frameLedgerPath` in all three runs to select the frame-ledger producer output. The reporter reads rendered and presentation rows from that directory and checks the producer sidecar, route-frame identity CSV, digests, counts, clock domains, protocol, target and source/hardware/route/workload identities. Physical frozen profiles require a producer ledger declaring `evidenceScope: "physical"` for every run. Missing scope yields `missing_evidence`. Synthetic scope or a machine model beginning with `VirtualMac` or `Synthetic` yields `invalid_evidence`. Legacy root-level CSV bundles remain available in diagnostic mode. The producer scope and machine model are declarations. The reporter checks their consistency and does not independently attest the hardware.

All interactive event timestamps use the same host monotonic clock measured from route start. The manifest records the measurement window as route seconds 60–240; frame, presentation, and resource samples must stay inside that window and cover its beginning and end. `captureEvidence` records accepted submissions, received and missing callbacks, invalid timestamps/pairs, pause boundaries, exclusions, interval count, rendered frame count, and offscreen sample count. The reporter reconciles each counter with its corresponding CSV and rejects missing callbacks, invalid samples, excluded submissions, pause boundaries, and counter/stream disagreement. In ledger mode, zero offscreen samples mean those optional diagnostic metrics are unavailable: the report emits a zero sample count, `offscreenTimingAvailable: false`, and null offscreen CPU/GPU distributions. Zero offscreen samples are not qualification evidence. If the ledger declares a positive count, a matching root-level `offscreen.csv` is required; the manifest, producer sidecar, and row count must agree.

The workload fingerprint is the stable scene ID plus SHA-256 of the included canonical settings JSON. The report requires non-empty `contentVersion`, `renderMode`, target cadence and dimensions, at least one explicit `qualityOptions` entry, and `reconstructionSettings` (`null` for native output, or a non-empty object with a method for reconstructed output). It recomputes the settings hash and requires the three runs to match it, the model identifier, macOS version, GPU, memory, display ID, display mode and refresh, source build, route trace, and target configuration.

`cpu_ms` measures host wall time from the start of per-frame render work through command-buffer commit; it excludes GPU completion waits and presentation. `gpu_ms` measures the submitted Metal command buffer's GPU start-to-end duration. Offscreen timings use the same definitions but remain a separate data lane. Pixel digests cover decoded RGBA8 channel bytes in top-to-bottom row order, with no row padding, color transform, or alpha premultiplication; they do not hash PNG encoding, compression, or metadata.

## Prepare a fixed native current-device replay

For a fixed direct SDR diagnostic, stage a private copy of one finished run
under `run-01`, `run-02` or `run-03`. Place the original `capture-events.jsonl`,
`resource-samples.csv`, `resource-binding.json` and `pixels` directory directly
at the run root, alongside the exact hardware report, settings and route.
Keep the originals. Run the frame-ledger producer on this event stream into
a new `frame-ledger` directory there.

For recorder build `streamed-sector-native-sdr-readback-v2`, also copy
`capture/route-start.json` to the run root. Use its `capturedAtUTC` in
`run-input.json`. Preparation and subsequent reporting check this UTC instant
and the sidecar's event digest against the manifest and v1 producer ledger.
This binds the declared start to that recording without attesting the wall clock.

Use the same `run-input.json` fields listed below. Supply the actual route
start in UTC, physical model and verified source cleanliness. Never infer
these from file dates or a successful process exit. Stop writers first.

```sh
python3 Scripts/report-physical-mac-captures.py --prepare-current-device-run "$CAPTURES/run-01"
```

This command requires a physical v1 `current_device` ledger, one fresh
presentation per measured tick in order and no skipped route steps.
Frame 1 corresponds to `route-3601` at 60 Hz. The settings must bind
`qualityOptions.sampleFrameID` and `qualityOptions.sampleRouteFrameID`.
For frame 180 at 60 Hz the expected route step is 3780 and the two files
are `pixels/visual-samples/fixed-180.internal.png` and
`pixels/visual-samples/fixed-180.output.png`. The command verifies the
resource binding, requires identical internal and output hashes on every
frame of the shared SDR surface, checks both decoded images against the selected frame,
and derives the counts and image paths. It creates a new `run.json` only
after validation. Preparation leaves performance unverified. Other v1
recorders can continue supplying their own full manifests.

## Prepare an adaptive run

For a v2 adaptive capture, use a private, caller-owned directory named
`run-01`, `run-02` or `run-03`. Finish the [Swift export and ledger production](physical-mac-frame-ledger.md#export-a-finalized-report)
before proceeding. Keep the original `capture-events.jsonl`, PNGs, and
`resource-samples.csv` and [resource binding](physical-mac-frame-ledger.md#adaptive-resource-measurements) together. Add the exact hardware, settings and
route files used for this capture. Stop all writers to the directory.

Supply `run-input.json` using the v1 manifest fields below. Record the
actual route start, build, window and device. Preserve the frozen settings
and hashes. Never substitute a new hardware snapshot or infer clean source
state from the executable.

| Input | Required fields |
| --- | --- |
| Run | `schemaVersion` (1), `runId`, `runIndex` (1–3), `capturedAtUTC`, `hostProfile`, `machine.modelIdentifier` |
| Files | `hardwareReportPath`, `frameLedgerPath` (producer output directory) |
| `capture` | `warmupSeconds`, `measuredSeconds`, `targetFPS`, `outputMode`, `internalWidth`, `internalHeight` (first measured tier), `outputWidth`, `outputHeight`, `reconstructionMethod`, `displayID` |
| `captureWindow` | `clock` (`host-monotonic-seconds-from-route-start`), `startSeconds` (60), `endSeconds` (240) |
| `source` | `commit`, `buildId`, `binarySha256`, `dirtyTree`, `toolchain` |
| `workload` | `sceneId`, `settingsPath`, `settingsSha256` |
| `route` | `routeId`, `tracePath`, `sha256` |

```sh
python3 Scripts/report-physical-mac-captures.py --prepare-adaptive-run "$CAPTURES/run-01"
```

The command checks the event stream against the producer input digest,
derives `captureEvidence` from ledger counts and selects the earliest
sampled frame for `pixelEvidence`. Supplying either derived field is an
error. The same single-run validator checks all presented tiers, pixel
pairs, timing and resource coverage before publishing a new `run.json`
without overwriting an existing file. Keep the printed manifest SHA-256.
Exit 3 indicates missing evidence and exit 2 indicates invalid inputs or
a write failure. Inspect failed attempts and retain them separately.

When a binding is present the reporter checks both digests, all frame and
route identities, and sample times. A reading must fall between its request
and the request time plus the full CPU duration, a conservative upper
bound. For adaptive runs it also must occur by GPU completion. A two-second
gap cannot hide a dropped reading from an occupied second. The reporter
returns the checked CSV digest in `frameLedgerEvidence.resourceSamplesSha256`.

Older bundles without a binding remain readable for diagnostics. A physical
adaptive profile reports missing evidence without the binding. Recapture
with resource sampling enabled instead of attaching a binding after the fact.
Fixed-mode profiles retain their prior evidence requirements.

Preparation does not verify the provenance of caller declarations or
resource readings. It cannot qualify a run. Repeat for each run and use
the full report and frozen profile below for cross-run and review gates.

## Run and report

On the physical Mac, first build the release sample with at most two Swift compiler jobs. The following command gathers a point-in-time hardware snapshot and does not open a window:

```sh
swift build -c release --jobs 2
.build/release/aegis-demo --hardware-report > /path/to/run-01/hardware-report.json
sysctl -n hw.model
```

Record the observed model as `run.json.machine.modelIdentifier` on the same host. Keep the raw hardware report with the run so the GPU, unified memory, display mode, and refresh can be checked against the selected target. The bundle also needs an instrumented route producer to record the frame and resource streams.

The current CLI report describes `NSScreen.main`. The capture window must use that same display and record its Core Graphics display ID in `run.json`; if the route window uses another display, its producer must pass that window's `screen` to `NativeHardwareReport`. The reporter rejects mismatched IDs, so a main-screen snapshot cannot silently qualify evidence from a secondary display.

Use the same built binary for all three runs. Capture the route and frame/resource streams using the instrumented producer for the route under study. The existing interactive sample can request a presentation-interval file with `--record-presentation PATH`, but that text file and its console summary alone do not satisfy this contract.

After collecting all three runs, generate a machine-readable report at a new path:

```sh
python3 Scripts/report-physical-mac-captures.py /path/to/current-device-bundle \
  --output /path/to/current-device-report.json
```

Repeat on `base_m1_8gb` when evaluating that profile. In the backward-compatible diagnostic mode the script returns exit code 2 for missing, malformed, or inconsistent evidence and 0 for a valid bundle; it refuses to overwrite an existing report. It reports p50/p95/p99 and maximum CPU, GPU, offscreen, and presentation intervals. It also reports callback cadence, distinct presented frame IDs and their cadence, memory high-water, sampled thermal states, repeated presented frame IDs, unpresented rendered frames, repeated output pixels, and diagnostic counts above the target frame budget. Hitch counts are diagnostic only; this contract sets no quality-floor or failure threshold.

The `current_device` host profile permits diagnostic reporting and a separately frozen physical qualification profile. Both are scoped to the actual OS, device, display and workload recorded. A complete diagnostic bundle does not itself pass qualification. Every generated report sets `performanceTargets.status` to `unverified`. Complete metadata does not mean 4K/60 or 4K/30 passed. Establish quality floors and failure thresholds from physical baselines before qualifying an adaptive mode. Interactive cadence experiments stay separate from these fixed captures.

## Frozen-profile qualification

The report command has an optional qualification mode. The capture bundle remains schema v1; a frozen profile is a separate JSON input, and each run carries an adjacent `visual-review.json` sidecar for qualification. The existing capture manifest, `NativeHardwareReport` schema v1, and diagnostic report fields remain unchanged. The additive `qualification` report object is authoritative when a profile is supplied; the legacy `performanceTargets.status` remains `unverified` for schema v1 consumers.

```sh
python3 Scripts/report-physical-mac-captures.py /path/to/current-device-bundle \
  --profile /path/to/current-device-frozen-profile.json \
  --output /path/to/current-device-qualified-report.json
```

Use one profile and one bundle per hardware target. A physical profile has `schemaVersion: 1`, `evidenceScope: "physical"`, a stable `profileId` matching `m1_max_32gb`, `m1_max_32gb_adaptive_4k60`, `m1_max_32gb_8gib_game_footprint`, `base_m1_8gb`, or `current_device`, a monotonically increasing `profileVersion`, `acceptedBy`, UTC acceptance and freeze times, and a baseline report SHA-256, description, and `observedThroughUTC`. Its target binds the host tier, source commit/build/binary/toolchain, route ID and digest, scene and settings digest, render mode/cadence/dimensions/reconstruction method, and the existing 60-second warm-up, 180-second measurement, three-run protocol. Its budgets cover render CPU/GPU and presentation interval p95/p99/max, minimum distinct rendered-frame cadence among frames actually presented, target-budget and 1.5× hitch counts, process and Metal high-water bytes, maximum thermal state, and a visual review criteria ID. For a physical profile, `minimumObservedPresentationFPS` is the accepted minimum rate of distinct presented frame IDs over the 180-second measured capture window, and must equal the selected target FPS (30, 60 or 120). Callback cadence remains diagnostic: repeated presentations of one rendered frame do not increase the qualification cadence. The profile also carries `profileSha256`, calculated from canonical compact UTF-8 JSON after removing that field; the profile digest freezes all target, budget, baseline, and acceptance metadata.

A frozen `current_device` profile also binds `target.hardwareScopeSha256` to the declared model and the OS, device and display facts in the diagnostic report. Copy the top-level `hardwareScopeSha256` from the matching physical baseline report. It is the SHA-256 of compact, sorted-key UTF-8 JSON with no trailing newline containing exactly `machineModelIdentifier`, `gpu`, `gpuCapabilities`, `memoryBytes`, `activeLogicalCPUCount`, `macOSVersion`, `displayID`, and `displayMode`. The scope binds the declared facts and does not attest the machine. All other source, workload, visual review and frozen-budget requirements apply unchanged.

The baseline report must precede acceptance runs. Acceptance time must not follow the freeze time, and the evaluator rejects runs that began before the profile was frozen. A changed target, budget, baseline, or acceptance record requires a new profile version and digest. `acceptedBy` is a human review record, and the digest proves content identity only; it is not a signature or proof of who ran the capture. The repository currently has no accepted physical baseline floors or failure thresholds, so it ships no physical profile and does not choose new production thresholds.

Each fixed-mode v1 run directory contains `visual-review.json` with schema version, profile ID/version/digest, run ID, the reviewed output-pixel digest, criteria ID, pass/fail decision, reviewer, and UTC review time. The reviewed digest must match the bundle's paired output PNG. An adaptive v2 run instead uses `visual-review.json` schema version 2 with a `samples` array containing one decision for every captured visual sample. Each row binds its sample ID, frame ID, internal tier, and output-pixel digest to the captured sample; review time must be at or after capture and the latest sample's bounded drain. Every sample must pass for the run's visual gate to pass. A missing review file or captured visual-sample file is missing evidence. A v2 review whose `samples` array omits a captured sample, or a malformed, mismatched, or premature review, is invalid evidence; an explicit failed decision is a measured failure. These sidecars are separate from the strict run manifest so existing bundles keep their schema.

The evaluator reports each measured value, threshold, unit, and verdict for every run and the bundle's single hardware tier. A valid run can still fail a measured budget. Missing required evidence, invalid evidence, and measured failure are separate results. Diagnostic mode remains the default and reports evidence completeness with `qualification.status: "diagnostic_only"`; it returns 0 when the bundle is valid and does not qualify performance. It retains the legacy exit code 2 for missing evidence. Profile mode returns 0 only for a physical profile whose three runs pass. A synthetic profile can exercise comparisons but reports `synthetic_only` and exits 3. Missing profile/evidence exits 3, malformed or mismatched profile/evidence exits 2, and measured budget failure exits 4. The report is capped at 1 MiB and output files are never overwritten.

The evaluator processes one frozen profile per invocation and does not join separate reports into one verdict. Before comparing profile results, compare their full source tuples to confirm they use the same independently pinned game build. For a future Level 3 registry qualification v1, treat this complete evaluator report as run evidence and use its file digest for `runEvidenceSha256`; build the registry tier summary and its canonical `resultSha256` separately. Include the matching `NativeHardwareReport` snapshot and independently pinned consumer evidence in that registry record. The reporter's nested `qualification` object is not the registry qualification record, and its engine source tuple alone does not prove the consumer pin or a capability promotion. The evaluator does not collect captures, authenticate their producer, publish private artifacts, or establish hardware results without actual physical runs. Collect rights-cleared runs on the same independently pinned game build, then retain their reports, display configurations, and human visual decisions as evidence. A failed real capture is a valid evaluator result, but it is not a passed performance gate.

## Current producer gap

The native adaptive snapshot host supports opt-in callback collection,
paired images and resource sampling. The interactive lab's 4K preflight
only verifies hidden geometry. The lab does not automatically record a
route or assemble a physical bundle. Synthetic tests exercise the export,
ledger and manifest contracts. Independently pinned physical captures,
reviewed images and sustained performance remain separate requirements.

After callback drain, the snapshot host converts the two completed BGRA8
textures to RGBA8 in place in their respective CPU copies. PNG encoding
and SHA-256 use the same row order and channel bytes, including alpha.
The earlier of the caller's deadline and the five-second post-window
cutoff still applies. A missed or late pair remains missing. Exercise
the synthetic callback, deadline and byte-order checks locally with
`swift test --filter NativeSnapshotWorkingSetTests/testSparse`.

### Capture artifact integrity

The evaluator reads regular artifacts with explicit size limits and rejects detectable replacement or mutation during a read. For the producer ledger, the CSV bytes used to compute the metrics are checked against the declared output digests, even after the initial preflight; JSON route and hardware/settings digests likewise bind the exact parsed bytes. A capture directory must still be private and quiescent during evaluation. These checks are integrity safeguards, not an attestation of the provenance or quality of a physical capture.
