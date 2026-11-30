# ADR 0015: fixed-car rigid-motion reference

**Status:** package-only, serial offscreen benchmark. It does not change the renderer's public encode path, the existing static or temporal defaults, the native host, or a game consumer. It is not production motion-vector integration, temporal antialiasing, or MetalFX.

**Context and decision:** A correct camera-only vector does not describe a moving vehicle. The current `SceneSnapshot` has one built-in synthetic car pose but no general dynamic-entity identity, spawn generation, or previous-object-transform contract. The benchmark therefore shares only the current lab car's generated box mesh and eleven part transforms from `StreetRenderer`; it does not introduce a production entity identifier. Its private, separate identity attachment uses `part * 6 + face + 1`, bounded to 1–66, with zero for non-car pixels. The caller of this fixed-fixture harness supplies a nonzero UInt16 generation token and must change it for a replacement; matching generations on consecutive completed frames permit pairing. The identity is not transferable to a different car, changing part topology, another actor, or arbitrary scene snapshots.

**Alternatives:** Camera-only reprojection was rejected for the car because it omits object movement; treating array positions as public entity IDs was rejected because snapshots do not guarantee actor identity or lifetime. A general ID system and direct production integration are deferred until a consumer can supply a bounded, explicit lifecycle contract. Strict sampling remains the reference control; the wider subpixel policy is an experiment rather than a replacement.

The existing street renderer first renders the scene and its static-motion probe with the actual camera. A second, car-only Metal pass uses that frame's stored depth with equal-depth testing and current/previous generated part transforms. The pass generates previous-minus-current pixel displacement (X right, Y down) in R/G. B=1 means the previous clip-space projection was finite and inside the previous viewport; A=1 means that a selected sampled previous car identity and depth test passed. Neither marker guarantees color-history validity or detects geometry between the sample centers. Previous and current raster shifts are already in the matrices and hence in the vector; consumers must establish the appropriate jitter convention before using these values elsewhere.

A new actor, changed generation, explicit cut, camera invalidation or absent previous actor produces B=A=0. An offscreen car remains tracked, but re-entering pixels with an out-of-viewport previous projection have B=A=0. A car previously hidden by other geometry can have B=1 and A=0. The fixture uses fixed dimensions; a consumer changing dimensions must discard history and start a new harness. A failed encode or completion discards pairing. Nothing in this test establishes an engine-wide entity lifecycle.

**Sampling policies:** The default strict benchmark control requires a previous projection within 0.125 pixel of the nearest center, the same part/face ID at each of its 3×3 neighboring centers, and normalized Metal depth within 0.00001. The separate experimental subpixel policy requires a 4×4 same-ID neighborhood, four finite normalized depth samples in [0,1], depth range at most 0.00016, each corner within 0.00014 of the expected depth, planar diagonal residual at most 0.000002 and bilinear depth error at most 0.00001. Both current and prior face normals must point toward their respective eye with cosine at least 0.15. These conservative, synthetic-fixture thresholds are not world-distance tolerances or production confidence guarantees. The two policies make different tradeoffs: subpixel accepts substantially more of the rotating/jittered car but can reject strict-accepted samples, even when stationary.

**Validation:** `aegis-benchmark --rigid-motion-check` exercises the actual renderer at 256×256 without a window. A CPU double-precision oracle reconstructs every tagged current surface from the saved main depth and inverse current camera, undoes its current part transform, applies its prior part transform, and independently projects with the prior camera. It checks the tagged box face, vector sign and units, prior sampled identity and depth, viewport exit, and face orientation. Rotation, translation, combined camera/car motion and a shifted raster matrix are covered. A separate no-car render checks that the car pass matches the main renderer's changed-depth pixels. New generation, absence/respawn, camera cut, driving-mode invalidation, fully hidden-to-revealed and offscreen-to-reentry controls exercise lifecycle behavior. Negative controls corrupt part/face identities and inject alternating depth offsets that could cancel under bilinear interpolation; the subpixel policy rejects them. Synthetic 4×4 identity checks cannot certify unseen occlusion, moving-part topology, lighting/material change, transparency, or history reuse.

The optional `--evidence-dir EXISTING_DIR` retains bounded raw color, depth, ID and vector files plus matrices, part transforms, flags, policy, counts and timings; output names must be unused. CPU/GPU projection differences can move a sample across a discrete footprint boundary, so the report separates independently located subpixel footprints from accepted samples inside a 0.04-pixel CPU/GPU cell-boundary band. The latter still have their actual GPU footprint checked. No aggregate acceptance rate is a general quality score.

**Resources and follow-up:** The car pass adds two R16Uint identity textures, one RGBA32Float vector texture and one additional depth32Float texture: 24 logical bytes per pixel beyond a main depth and motion-only static diagnostic. At 1280×720 this is 22,118,400 bytes. Each timed harness reserves 78 logical bytes per pixel including readbacks and existing diagnostic resources; three harnesses are resident for alternating comparison, before driver overhead and scene resources. Per-harness dimensions, allocation and working-set requests are bounded before allocation; the fixture accepts no external assets and validates its finite car pose and nonzero generation. GPU timings cover a separate car command buffer; the unchanged main scene plus static diagnostic is timed separately, so these numbers are not total frame cost.

A MetalFX pilot still needs a real actor identity and generation contract, lifecycle synchronization, a combined static/dynamic motion input in the actual rendering path, coverage for other moving/deforming/transparent objects, correct scaler-specific vector and jitter conventions, color/depth/motion resource compatibility, resize/cut handling, and a real encoded temporal sequence with quality and cost tests. Reactivity, exposure/material changes, unsampled visibility and presentation must be evaluated separately. This experiment alone proves none of those integrations. Reconsider an integrated design when an actual consumer supplies stable actor generations and synchronized previous transforms, then validate it against moving occluders, re-entry and sampled-visibility failures before enabling any temporal consumer.


## Explicit box actor identity

A game using `BoxSceneSnapshot` can supply a lifetime `ActorID` with each box. IDs are scoped to a game-owned scene stream and must change on actor replacement or respawn. Snapshot construction rejects duplicate supplied IDs. `rigidBoxPairs(previous:)` matches same-size boxes by ID in current submission order and skips new, absent, anonymous, and resized boxes. The caller supplies the immediately preceding successful snapshot and passes nil across cuts, resets, or failed or skipped submissions. A Metal regression confirms byte-identical color output with and without IDs.

The pair supplies CPU pose data. The renderer's shader inputs and history path stay independent of the ID. A later GPU pass must synchronize completion, project reference points with the actual cameras, and test viewport exits, occluded surfaces, and disocclusion before a temporal consumer can use its output.


## Registered rigid mesh poses

`StreetRenderer.encodeTrackedMeshes` encodes the explicit scene and stamps each identified, rigid registered placement with the version of the upload it used. Each upload owns an independent marker, so replacing an entry, evicting and re-adding a handle, or replacing the entire renderer invalidates older pose pairs. Unaffected uploads remain pairable. The frame keeps only pose values and version markers. Metal resource retirement stays with the existing submission owner.

`RegisteredMeshFrame.rigidPairs(previous:)` pairs lifetime IDs and upload versions at unchanged scale. Duplicate IDs across boxes and placements are rejected when constructing the snapshot. Anonymous placements, legacy decorations, and the configured skinned mesh are excluded. Callers reuse only receipts from consecutive successfully completed commands on the same scene stream and clear the previous receipt across cuts, view changes that invalidate history, skipped frames, and failures. The offscreen test verifies motion and readback across reordering, replacement, and eviction followed by reuse of the same handle. Native history integration remains open.


## Offscreen registered mesh projection

The package-only `RegisteredMeshMotionDiagnostic` encodes the explicit scene normally and then uses the same indexed geometry, camera, and completed pose pair for a separate projection pass. The motion target is RGBA32Float. It and the R16Float coverage target together use 18 logical bytes per pixel, capped at 160 MiB. The pass loads current scene depth and tests equality without writing depth. Only rigid registered meshes with matched lifetime IDs, scale, and upload versions participate. Callers submit serially, wait for completion, and clear the prior frame at cuts, skips, and failures. A recreated diagnostic has a separate identity.

Red and green report previous minus current coordinates in pixels, with X to the right and Y down. Blue marks a finite previous projection within the viewport and normalized Metal depth range. The initial projection-only version left alpha zero. Current depth rejects surfaces behind an opaque occluder. A bounded coverage pass replays the current opaque scene with the original vertex functions and adds one for each fragment matching stored scene depth. The vector pass accepts only a count of one, so equal-depth ties emit zero even when the tracked mesh won the original draw order. The pass can also conservatively reject a pixel covered by extra replay geometry. Exact ownership, previous visibility, history acceptance, and combining this output with other motion sources are separate requirements.

The 128 × 128 M1 Max test traces double-precision camera rays through a rotated plane and independently projects corresponding points using the previous pose and camera. It checks stationary motion, combined rotation and translation with camera motion, previous viewport exit, fresh actors, diagnostic recreation, current occlusion, and reveal. It compares the motion mask against the main color-pass silhouette and checks exact color parity with the probe disabled. Run `swift test --filter RegisteredMeshMotionTests` with physical Metal access to reproduce the numeric results.


The coplanar control renders an unsupported green mesh ahead of a registered red mesh with the same depth. The color output matches the green-only image. On the M1 Max the original equal-depth projection emitted 1,112 vectors into those pixels. The coverage check rejects all of them. A same-handle anonymous duplicate also produces zero vectors. A separated surface behind the tracked mesh leaves its vector image unchanged. The coverage pass costs one additional opaque geometry traversal when pose pairs exist and is limited to the existing bounded street layouts. Its incremental texture storage is two bytes per output pixel, at 16,588,800 bytes for 3840 × 2160. This offscreen diagnostic has no presentation or production GPU budget acceptance.


## Sampled previous visibility

The diagnostic now writes a frame-local actor slot and exact fragment depth bits into an RG32Uint attachment. It alternates two attachments and pairs slots by game-owned actor ID, upload version, and unchanged scale. A receipt is eligible only if it refers to the latest successful GPU completion. The diagnostic retains at most one command and refuses a second encode while that command is pending. Submit each successful encode, wait before reusing the textures, and pass nil across cuts and resets. An older receipt from the same diagnostic or any receipt from a recreated diagnostic cannot access history.

Blue still reports geometric projection availability. Alpha now reports sampled previous visibility. The previous projection must land within 0.125 pixels of a center, all nine neighboring actor slots must match the paired registered actor, and the center's normalized depth must agree to 0.00001. The test rejects both unsupported and differently identified occluders. On the M1 Max, 978 of 1,112 stationary mesh pixels accepted history and matched the independently eroded silhouette. All 1,112 projections after a reveal rejected history. The surface check remains conservative and sampled. It cannot identify identical-depth sub-surfaces of one actor, certify color reuse, or cover skinned or transparent geometry.

The two new targets add 16 logical bytes per pixel. Total diagnostic storage is 34 bytes per pixel, capped at 288 MiB, excluding scene targets, the readback, and driver overhead. At 3840 × 2160, the diagnostic targets alone consume 282,009,600 logical bytes. Color output remains byte-identical on the offscreen control. Production memory and GPU-cost acceptance remain open.


## Packed sampled surface data

The offscreen diagnostic defaults to two R32Uint surface targets. Seven high bits hold the nonzero actor slot. The low 25 bits store normalized depth rounded on a `2^-24` grid, including both endpoints. A zero word marks absent history. The original rigid-only format offered 127 identity codes for up to 32 placements. The packed depth comparison subtracts half a quantization step from its tolerance so quantization can reject a borderline sample without broadening acceptance. The exact-depth RG32Uint version remains selectable as a benchmark reference through a shader specialization.

Total diagnostic storage falls from 34 to 26 bytes per pixel, including motion and current coverage. At 3840 × 2160 that is 215,654,400 bytes, a reduction of 66,355,200 bytes before driver alignment. The packed diagnostic limits its allocations to 224 MiB. The matched report uses one common scene color/depth target and runs both variants serially with identical work. Run `aegis-benchmark --registered-mesh-motion-report` on physical Metal to measure full GPU command and CPU encode costs at 720p and 4K. The M1 Max regression compares full motion and color outputs against the unpacked reference and checks occlusion and reorder controls.


Two M1 Max release runs used 12 rotating rigid meshes, 12 warmup pairs, and 120 alternating measured pairs. At 4K, full-command GPU medians were 0.5767 → 0.5607 ms and 0.3991 → 0.3966 ms. At 720p they were 0.2099 → 0.2107 ms and 0.1335 → 0.1327 ms. Tail times varied across runs. This establishes the logical storage reduction and fixture parity. A consistent speedup, production frame pacing, and actual process residency remain unverified.


## Mixed static and rigid projections

The package-only diagnostic can project the immutable procedural scene through both actual cameras into the same motion target as tracked rigid meshes. It uses current stored scene depth and the existing sole-fragment coverage test. The previous view must come from the same renderer's completed geometry generation. Static pixels report geometric reprojection in RGB and keep alpha zero. Rigid pixels retain the existing previous actor and depth checks. Background, foreground boxes without motion support, and ambiguous surfaces cannot contribute a projection. Recreating the renderer or clearing its previous receipt discards pairing.

The 128 × 128 offscreen test checks a moving camera over a synthetic road and a moving mesh. It compares road motion with an independent double-precision ray-plane oracle, compares rigid vectors against the registered-only run, and checks exact color parity. Both sources share the packed diagnostic's existing 26 logical bytes per pixel. A prior static view adds one draw to the vector pass. In a scene without tracked rigid meshes, static projection also activates the coverage pass. Run `aegis-benchmark --combined-mesh-motion-report` to compare matched packed runs with and without static projection at 720p and 4K. Static history acceptance, other dynamic motion sources, and interactive reconstruction are still open.

On the M1 Max, the test produced 11,663 static and 1,001 rigid projections with a maximum road-oracle error of 0.000754 pixels. Two release benchmark runs measured full-command GPU medians of 0.2937 → 0.2997 ms and 0.2982 → 0.2994 ms at 720p, and 0.8753 → 0.8920 ms and 0.9615 → 0.9829 ms at 4K. Pairs alternated order over 120 samples after 12 warmups. These serial offscreen timings measure the synthetic command, independent of displayed cadence.


## Mixed static visibility reference

The mixed diagnostic optionally records a stable static box-face identity and exact normalized depth in the existing unpacked history attachments. Static faces use a separate identity namespace from registered actors. Both use the same nearest-center test, 3 × 3 identity neighborhood, and normalized depth tolerance. The reference records faces on the first frame, with zero historical acceptance, and requires the same renderer generation to pair static projections. A box occluder leaves the road's newly revealed projection available while invalidating its prior history.

Select the unpacked reference with both static projection and static history enabled. This path consumes 34 logical bytes per pixel overall, with the same attachment count as the existing exact-depth rigid reference. The packed 26-byte path and default scene rendering are independent. Run `aegis-benchmark --static-mesh-history-report` for matched exact-depth projection-only and sampled-history runs at 720p and 4K. This is an offscreen correctness reference. Broader previous-surface coverage and native MetalFX remain open.

The M1 Max test accepted 8,378 static samples at rest and 202 of 11,663 static projections during the tested camera pan. Projection and color controls matched, and the revealed road sample rejected history. In two release runs, full GPU command medians went from 0.3037 to 0.3306 ms and 0.1888 to 0.2085 ms at 720p, and from 0.8506 to 1.0045 ms and 0.5412 to 0.6674 ms at 4K. Each run alternated 120 measured pairs after 12 warmups. Low acceptance during movement makes this a conservative reference for future sampling experiments.


## Conservative subpixel visibility for mixed static motion

A second exact-depth static policy uses the existing conservative face-angle and planar-depth tests. The previous sample requires a 4 × 4 neighborhood with the same static face ID and four exact depth samples. Both views need a face cosine of at least 0.15. The normalized depth range, planar residual, and reconstruction cutoffs are shared with the existing static reference. Rigid validation, color, projection values, and texture storage stay the same. The strict policy remains the default reference.

The 128 × 128 pan accepts 855 static samples with the subpixel policy versus 202 with the strict policy. The subpixel policy rejects a grazing sample accepted by strict. A steep nearby road sample is conservatively rejected by the depth-spread gate at that coarse resolution. The same road location at 512 × 512 accepts stationary history, emits no vectors while covered, and rejects history when revealed. These controls do not establish temporal color quality. Run `aegis-benchmark --static-mesh-subpixel-report` on physical Metal for the matched 720p and 4K exact-depth workloads.

Two M1 Max release runs measured full GPU command median time of 0.3315 → 0.4990 ms and 0.1455 → 0.2154 ms at 720p. At 4K they measured 0.6722 → 1.1090 ms and 0.6722 → 1.1200 ms. Each test alternated 120 measured pairs after 12 warmups. The separate static-history benchmark still passed its occlusion, corrupted identity, and cancelling depth controls. The additional sampling cost and limited coarse-resolution coverage leave this policy experimental.


## Mixed HDR color quality reference

Run `aegis-benchmark --mixed-temporal-reference` to render six frames each of a front checker and an oblique asymmetric wall with a moving rigid occluder. Offscreen 128 × 128 linear HDR captures use the same renderer, mip derivatives, and subpixel shift for the diagnostic and current-only control. The offline CPU comparison mixes one prior raw color sample at equal weight only when the diagnostic accepts history and the complementary phase selects the exact checked nearest center. A 12 × 12 same-frame raster grid estimates pixel color, with an independent 8 × 8 convergence control. The reported screen-space residual change compares consecutive errors relative to each frame's grid mean. The first frame and explicit cut require current-only parity.

The M1 Max comparison reduced the front checker RMS error from 0.068135 to 0.065549 and the oblique holdout from 0.053775 to 0.053253. Screen-space residual changes decreased from 0.118902 to 0.111433 and 0.091925 to 0.089696. Grid-to-grid RMS differences were 0.003529 and 0.002258. No color changed on 3,450 measured reveals. The metrics describe the visible wall region and do not grade the moving actor's image quality. CPU readback and resolve, these two fixtures, and short sequences before a cut leave native GPU temporal reconstruction, production ghosting, and display pacing open.


## Mixed HDR GPU resolve equivalence

The mixed benchmark now dispatches a Metal compute resolve and checks every HDR output pixel and contribution bit against the independent CPU policy, rounded to RGBA16Float. History stores the preceding raw frame. The first frame and camera cut require current-only output and an empty contribution mask. Both original quality fixtures retain their lower error and unchanged measured reveals after GPU rounding.

Run `aegis-benchmark --mixed-temporal-gpu-report` for matched sequences at 720p and 4K. Both variants render the same HDR scene and encode the same mixed visibility diagnostics. The candidate adds the GPU resolve and raw history copy. The timings exclude CPU readback and compare full command execution. Display throughput requires a separate measurement. Resolve targets are 18 logical bytes per pixel, including previous raw color, output color, and contribution flags. They add 16,588,800 bytes at 720p and 149,299,200 bytes at 4K before driver overhead. The initial implementation was confined to the benchmark.

On the M1 Max, GPU and CPU matched all 196,608 resolved HDR pixels and contribution flags across the two six-frame trials, with zero changes at the 3,450 measured reveals. At 720p, matched GPU command medians were 0.2258 → 0.3529 ms and 0.2176 → 0.3355 ms. At 4K they were 1.3116 → 1.9142 ms and 1.3175 → 1.9249 ms. Each run alternated 120 pairs after 12 warmup pairs. Relative to motion-only, resolve plus copy cost approximately 0.12 ms at 720p and 0.60 ms at 4K in this fixture.


## Rotating raw HDR targets

The benchmark can now swap current and previous raw HDR targets after each successful GPU command. The second raw target replaces the same-sized copy history texture. No extra textures are needed. Supersampled color-only captures use the next raw target and never advance the rotation. A camera cut or omitted resolve makes the next result use current color until a matching raw frame has been retained.

Both GPU policies matched the CPU-rounded HDR color and contribution flags for every measured pixel. The cut, moving reveal, and skipped-resolve controls produced current-only color. Run `aegis-benchmark --mixed-temporal-rotation-report` to compare the two forms of history storage with the same scene, motion pass, resolve, and texture budget.

On the M1 Max, full GPU command medians fell from 0.3492 to 0.3100 ms and 0.3415 to 0.2994 ms at 720p. At 4K they fell from 1.8941 to 1.7355 ms and 1.8970 to 1.7380 ms. Each release run alternated 120 measured pairs after 12 warmups. Resolve storage remains 18 logical bytes per pixel. The timing comparison is serial and offscreen.


## Overlapping raw-color commands

Run `aegis-benchmark --mixed-temporal-overlap-check` to verify the raw-color lifetime independently of the serial mixed-motion diagnostic. The fixture submits at most two retaining commands to one Metal queue. The raw, motion, resolve, and contribution textures use tracked hazards. Each command copies its result to separate readback buffers before any later command can overwrite the shared targets. [Apple Metal resource synchronization](https://developer.apple.com/documentation/metal/resource-synchronization).

A shared event holds the second command after a completed first frame. The second can read the first frame's raw color. The third sees a pending predecessor and uses current-only color. The fixture rejects a third outstanding submission and a foreign command queue. After the event releases both commands, it checks every color and contribution pixel, then verifies history recovery, cut fallback, and exact retention of the earlier readbacks while the targets are reused. The motion input is synthetic. Real mixed-motion history still needs bounded overlapping submission and integration into the native host.

Eight M1 Max release repetitions passed at 128 × 128. The serial mixed-image and HDR/SDR offscreen overlap regressions also passed. The fixture tests pending-frame fallback and command validation. GPU error injection and multi-queue execution are outside this reference.


## Overlapping mixed-motion commands

The package diagnostic accepts a two-command limit as an offscreen opt-in. The default remains serial. Two sampled surface targets alternate while coverage and motion are shared tracked textures. Commands must be retaining, committed in order, and use the same queue while work is pending. Only the latest completed receipt can supply history. A pending predecessor yields zero historical vectors without blocking submission. Each command copies its vector output before later work can reuse it. The diagnostic adds no textures in two-command mode.

Run `aegis-benchmark --registered-motion-overlap-check` for the real renderer control. A GPU event holds one command while another submits a moved registered mesh. The benchmark rejects an uncommitted predecessor, a foreign queue, and excess pending work. The second frame matches a serial history frame, the third matches a serial current-only frame, and the next completed frame resumes history without altering earlier readbacks. The initial fixture verified the mixed-motion producer separately from the raw HDR resolve. Native composition, representative production workload timing, and GPU error injection remain open.

Eight M1 Max release repetitions at 128 × 128 matched the serial captures. The completed predecessor supplied 1,746 accepted history samples, while a pending predecessor supplied zero. The separate raw-color overlap and mixed temporal quality benchmarks still passed.


## Composed overlapping motion and HDR resolve

The registered-motion overlap check now encodes real HDR scene color, mixed visibility vectors, and the GPU history resolve in each command. It uses the same checker wall and moving occluder as the serial reference. The frame receipt explicitly reports whether the immediately preceding completed frame was accepted. The color pass uses that receipt to select the history branch, and each command captures raw color, vectors, resolved color, and contribution flags before the shared targets are reused.

On M1 Max at 128 × 128, the first frame, completed-predecessor frame, pending-predecessor frame, and recovery matched serial copy output byte for byte. There were 433 contributed samples with completed history, zero during pending fallback, and 7,069 after recovery. The pending frame matched its current raw color exactly. This check exercises the composed offscreen path. Native presentation and representative in-game history coverage remain unverified.

Eight M1 Max release repetitions passed with two raw targets and one shared scene depth target. The independent raw-color overlap and serial mixed-image quality tests also passed.


## Native HDR temporal lab

`aegis-demo --temporal-lab` opts an explicit rigid fixture into the shared Metal resolve before the existing SDR tone map. It rotates two raw HDR targets on the renderer queue and accepts history only from a completed preceding frame. Reset, skipped draws, abandoned commands, and changed drawable dimensions clear history. A resize defers submission until the previous target set completes. Incompatible depth or a diagnostic budget miss uses the existing HDR path where its own attachments fit.

The original exact-depth diagnostic and HDR targets total 60 logical bytes per pixel, before drawable, depth, driver, and other scene allocations. The lab checks a 512 MiB ceiling and one eighth of the device's reported working-set recommendation when available. At 4K that exact-depth configuration accounts for 497,664,000 logical bytes. The option is scoped to the explicit rigid sample. Skinned and streamed scenes keep their established paths.

On M1 Max, `--temporal-lab-check` measured 433 contributions at 128 × 128 and 673 after re-pairing at 256 × 128. Reset and abandoned-command recovery reproduced the first SDR pixels exactly. A gated resize deferred allocation until GPU completion, then matched a fresh resized frame. The release background smoke presented three drawables. The lab check and smoke exercise different evidence. Representative visual quality, displayed 4K cadence, production resource residency, and interactive MetalFX remain open.


## Native temporal cost and memory report

`aegis-demo --temporal-lab-report` submits the same 12-position synthetic route through the native pass encoder with HDR-only and temporal HDR. Both use the same output and depth targets. The temporal mode adds raster jitter, mixed-motion validation, and the resolve before tone mapping. The headless report alternates the order of 120 measured pairs after 12 warmup pairs. It reports CPU command-and-encode time, full GPU command time, and serial wall time separately. Untimed contribution readbacks sample one paired frame and an explicit reset. Device allocation and process physical footprint are separate counters and can overlap.

In two release runs on M1 Max, 4K GPU medians were 0.3911 → 1.9668 ms and 0.3927 → 1.9567 ms. At 720p the results varied from 0.2221 → 0.7048 ms to 0.0954 → 0.3109 ms. The paired sample contributed on 550,798 of 921,600 output pixels at 720p and 2,630,277 of 8,294,400 at 4K. Reset contributed zero. During the 4K paired run, the device reported 673,742,848 allocated bytes across both modes and shared resources. Its immediate post-teardown reading was 393,216 bytes. Process physical footprint remained above 612 MB immediately after teardown. This single post-teardown sample cannot determine when process accounting settles or whether sustained resource residency is acceptable.

This synthetic route exercises the native pass encoder offscreen. It provides no display interval, interactive workload, thermal soak, or production image-quality acceptance.


## Repeated native resize and teardown

`aegis-demo --temporal-residency-report` keeps one encoder and both offscreen output/depth sets alive while alternating 720p and 4K four times. Each size renders two frames. The first clears history and the second re-pairs. The command releases the renderer, encoder, and offscreen targets before sampling device allocation and process physical footprint at four intervals, with requested and actual delays recorded.

In two M1 Max release runs, reported Metal allocation was exactly 170,639,360 bytes at each 720p phase and 618,053,632 at each 4K phase, including the shared output sets. It fell to 737,280 bytes at teardown and remained there through the delayed samples. Process physical footprint was approximately 593 MB immediately after teardown, fell to 153 MB at the first delayed sample around 110 ms, and held there through approximately 1.6 seconds. Repeated size changes showed no growth in live device allocations during this fixture. The process counter and device counter describe different accounting. Long sessions, game assets, memory pressure, and production residency remain open.


## Packed static face history in the native lab

The packed format reserves the high bit for static faces. The other 31 bits hold a 13-bit face ID and an 18-bit depth code. Rigid history retains its depth precision and supports up to 63 nonzero codes for the existing 32-placement limit. Static normalized depth is encoded from 0.875 through `1 − 2^-21` in steps of `2^-21`. Samples outside the interval keep their geometric projection and reject history. The depth policy subtracts a quantization allowance from depth-spread, planar-residual, and reconstruction tolerances. The renderer uses the exact-depth history path if its static face count exceeds 8,191.

The packed native lab uses 52 logical bytes per pixel, down from 60. At 3840 × 2160 that saves 66,355,200 bytes. The M1 Max pan retained all 855 static samples accepted by the exact path. Both HDR quality fixtures retained exact resolved color without accepting new history. A close wall out of the packed depth range kept its projection and rejected its old color. The native reset and resize checks retained their measured contribution counts. This storage change remains scoped to the optional lab.

The packed 4K report contributed on 2,630,277 pixels, the same as the recorded exact-depth paired sample. Device allocation in that report was 606,896,128 bytes across both paths and shared targets, compared with 673,742,848 in the recorded exact-depth runs. These are separate process runs. The packed full-command median was 2.0174 ms, so the evidence establishes a storage reduction without establishing a speedup. The release background probe again presented three drawables.


## Native temporal and current HDR presentation capture

The lab accepts the same requested cadence and interval recording as the existing native path. Use `--current-only` for the matched HDR control. Each drawable callback carries the path actually encoded by its command. The capture summary counts temporal presentations, the subset with a completed predecessor, and current-only presentations. The predecessor count reports pairing, which can occur with zero pixels accepted for color history. Missing and invalid callbacks do not enter these counts. The normalized interval file format is unchanged.

On the M1 Max, two release background runs requested 60 FPS on a screen advertising 120 Hz. Both reported three valid presentations and observed 2400 × 1520 drawables. The temporal trace reported three temporal frames and the HDR control three current-only frames. Both interval files contained two intervals and each capture had missing callbacks at finish. These runs verify mode attribution and recorder wiring. A sustained, visible, representative route requires a separate capture.
