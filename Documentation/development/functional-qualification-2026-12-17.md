# Scoped functional qualification, 17 December 2026

This pass covers the 36 entries that started below Level 3. The initial pass yielded 30 scoped
Level 3 entries, 17 integrated entries and three experimental entries.
The [registry](../../CAPABILITIES.json) is authoritative for the exact supported
scopes, controls, exclusions, digests and reviewer
decisions. Use the [inventory](validation-lab.md#registry-inventory) with both full pins
to distinguish a tested pair from an untested checkout.

## Evidence boundary

The independent workload pins AEGIS `0024ec6edd3a1242103c5a4c4e926621e64dddbf`.
Its clean tracked archive and locked dependency graph were checked against the consumer revision
in each record. Subsequent AEGIS changes, including the local diffuse volume and the contact
mixer, are outside this evidence. All previous Level 3 records retain their original data.
A row qualifies only the named workload. No dependency, broad issue or performance tier
inherits that decision.

The physical host was an Apple M1 Max with 32 GiB on macOS 27.0.1. Runtime captures are
offscreen. The default SwiftPM release test link failed on private generic metadata
both incrementally and in a fresh scratch directory. The native backend linked the release game.
Building tests with `swift build --build-tests` lacked testability. A separate native
release test build with `swift test -c release --build-system native -Xswiftc -enable-testing`
used the same sources, locks and toolchain. The measured game executable remained unchanged.
Test time and peak RSS are for the focused XCTest processes, not frame times or total GPU
memory. Build failures were retained. Capture paths, art and private logs are omitted.

- Two clean factory Blender 5.3 exports reproduced both embedded glTF, GLB and V6 pack
  variants. Intermediate Blender saves differed. The compiler took 0.462 s and 10,534,912
  peak resident bytes in the measured batch. The complete offline batch took 3.373 s and
  264,273,920 peak resident bytes. Material ranges were compared in the data. The consumer
  uses its own tint. Invalid input, refused overwrite and subsequent good cooks were checked.
- The game reproduced eight checkpoints and both frames after a separate-process replay.
  A reused output directory was refused. A 53-frame box interaction reset to the initial
  image. Entry and exit showed zero blocked camera frames on the 235-step doorway diagnostic.
- Each of the three geometry paths produced 118 captures and the same 60 simulation samples.
  Direct and full-detail indirect output matched. Distance reduction changed 16 views and
  avoided 106,236 submitted vertices over 20 coarse draws. This measures submissions only.
- The vehicle control counted 0, 35,130, 35,134 and 0 pixels above one input pixel of
  horizontal motion. The cut, native recovery and spatial comparison pairs matched. This
  leaves mixed history, reveal quality and foreground presentation open.
- A one-byte-short copy of the cube resource failed at the game reader. Restoring the original
  bytes restored sampling. Separate engine tests at the same pin covered invalid GPU inputs.

Two enabled offscreen adaptive surveys each reduced the 3840 by 2160 source to 1920 by
1080 under load. Rejected scaling recovered the native image immediately and matched the
1024 by 576 reference after resize. The path did not sustain 4K at 60 fps.

The separate live AEGIS preview on the built-in 3456 by 2234 panel reported visible with
a first drawable timestamp of zero. No presentation was credited. The engine-only
3840 by 2160 replay and the independent game readbacks do not satisfy the display gate.

## Reviewed workloads

| Capability | Exact Level 3 boundary |
| --- | --- |
| `axis_aligned_interior_geometry` | Authored axis-aligned rooms. Cross each entry and exit, reconcile opaque walls with collision and render one 235-step doorway path both ways. |
| `bounded_metal_cube_array_upload` | Two sRGB cube slots with nine mips, six oblique Metal samples and a single-pixel fallback. |
| `external_game_consumer` | Pinned native SwiftPM CLI game with eight offscreen views, objective completion and input bookmark recovery across processes. |
| `gameplay_sdk_and_audio` | Ordered interaction objective and replay, plus direct-path rain and 400-frame stereo tap on a game-owned offline audio sink. |
| `gpu_visibility_and_lod` | Full-detail GPU indirect culling versus direct draws. Separate distance reduction of whole thin fittings in a fixed offscreen survey. |
| `hardware_adaptive_quality` | Two 22-frame offscreen surveys reduce 3840 by 2160 input to 1920 by 1080 with spatial scaling and constrained detail under load. Injected rejection restores native immediately and on resize. |
| `offline_static_gltf_compiler` | Release CLI compilation of two pinned opaque embedded glTF variants into V6 JSON packs with one material and range on one Mac. |
| `production_asset_pipeline` | Two authored single-material assets from factory Blender 5.3.0 exports to embedded glTF and V6 packs on one Mac. |
| `production_physics` | Single box-floor physics scene with a pushable crate and box walker proxy, 150 push ticks, 180 rest ticks and reset. |
| `raw_rgba8_raster` | Exact 512-square RGBA8 reader for two authored surfaces with caller-specified dimensions. Linear and sRGB mip checks performed downstream. |
| `resource_accounting_and_residency` | Logical accounting for four caller-selected mip chains and a separate 25-sector window using declared byte costs. |
| `rigid_motion_vectors` | Fixed-camera opaque rigid vehicle motion over four offscreen frames at 1024 by 576. Count absolute horizontal velocity above one input pixel. |
| `screen_space_contact_occlusion` | Ambient-only depth contact pair at 640 by 360. Over 1% of the authored counter view darkens and at most 0.01% brightens. |
| `skeletal_animation_runtime` | Two-bone curb correction for walk, run and sprint with flat and airborne controls. |
| `specular_image_lighting_and_reflections` | Planar wet road reflected view at 512 by 288 and bounded versus full captures at 784 by 512, including camera turns. |
| `temporal_reconstruction_and_metalfx` | MetalFX on a nine-frame lateral jitter path at 1024 by 576 with cut reset, spatial comparison and native recovery. |

## Follow-up on the matched game revision

The follow-up used engine `372511fa895abc6aeac4bebdc54c1cd5635c143f` and
consumer `d45119d738d02a9172e56a239027f2a84ce7989c`. It brings the total to
32 scoped Level 3, 15 integrated and three experimental capabilities. Prior
records retain their original pins. On the same M1 Max configuration, each
focused release suite ran twice under a 120 s and 4 GiB process RSS limit.
Both suites completed without skips. Only the offscreen functional tier was tested.

- **Large-world position math (#71)**. In a 25-sector ring, travel west, east
  and back at bases of zero and one trillion metres. Check every local corner
  and payload exactly. Reject lossy origins, invalid eye offsets, excess distance
  and a failed upload. Verify successful return. The three tests peaked at
  0.25 s and 41,451,520 bytes. The separate native regional survey produced
  82 PNGs in 44.42 s with 631,308,288 bytes peak RSS. Staging checks coordinates
  before publication. Camera, collision and physical display continuity remain open.
- **Snapshot local lights (#74)**. Four vehicle views at 1280 by 720. Compare
  point and spot draws separately to the directional baseline. A distinct
  final emitter changed 251,368 to 382,204 pixels versus 31 emitters. Reversing
  input order and changing origin changed at most 79 pixels (limit 9,216).
  Reject duplicate instances and 33 matching lights, then reproduce the original
  pixels exactly. Four tests peaked at 0.59 s and 77,021,184 bytes. This uses the
  consumer's offscreen vehicle study. It leaves gameplay lighting, probe blending,
  contact shadows and indirect illumination open.

## Submitted vehicle frames and target lifetimes

The next independent game revision `00a9a03e52a746a6375ba771a8a1e9c803dcf492`
kept the same engine pin `372511fa895abc6aeac4bebdc54c1cd5635c143f`.
The registry now has 34 scoped Level 3, 13 integrated and three experimental
entries. Two optimized four-test runs on the 32 GiB M1 Max with macOS 27.0.1
had no skips or failures. Maximum elapsed time was 0.69 s and peak process RSS
was 78,102,528 bytes against limits of 120 s and 4 GiB per run.

- **Generic scene snapshots (#145)**. Render four 1280 × 720 vehicle views.
  Hold the submitted scheduled frame behind a shared event. Reject a duplicate
  mesh identifier and swap the active renderer to a replacement floor mesh.
  Signal the event and compare the pending output exactly with the direct
  reference. The replacement changed 250,307 to 368,279 pixels per view
  (minimum 100). Rebuilding the original renderer restored every pixel.
  This tests whole renderer generations. Hierarchy, prefab composition and
  shared material replacement remain separate.
- **Snapshot working set (#4)**. A single generation required a 7,995,392-byte
  target budget. Deny the overlapping 640 × 360 allocation through the shared
  ledger, preserve the old charge and reuse the old view. After drain, retry
  allocation at half size. Both target and shared counters returned to zero
  after each release. The old target was explicitly retained through completion.
  No physical pressure, presentation or rendering into the retry target was tested.

## Owned jobs, ground replay, material replacement and daylight

Consumer `7134d3bab34305f54f17f77bcf272548681c11a6` uses engine
`372511fa895abc6aeac4bebdc54c1cd5635c143f`. The release suites ran twice
on an M1 Max with 32 GiB and macOS 27.0.1, with a 120 s and 4 GiB process
RSS ceiling per suite. Both runs completed without skips. The registry now
covers 38 scoped Level 3, nine integrated and three experimental entries.
See [implementation details](capability-details.md) for the longer historical
descriptions and limitations retained outside the bounded registry.

| Scope | Max seconds | Peak RSS bytes | Observed behavior |
| --- | ---: | ---: | --- |
| Owned job queue | 0.11 | 33,308,672 | One worker, two pending slots. Refused excess decode, cancelled queued work, drained reservations and rejected closed admission. A new owner reproduced serial decode and all 286 states. |
| Entity components | 0.25 | 44,744,704 | Three ground windows at a distant base, 75 visits. Typed sector and vertex-count components stayed aligned on unload and return. Invalid ticks and failed uploads preserved state. |
| Registered materials | 0.79 | 83,886,080 | A split deck under vehicles used shared material values and mesh-local handles. Independent changes affected 119,938 and 181,744 pixels with zero overlap. Invalid bindings failed and the held and restored frames matched exactly. |
| Diffuse probe study | 0.13 | 38,338,560 | A CPU probe lattice and Metal opening field along 55 doorway samples agreed with an independent reconstruction within 0.000123 linear RGB (limit 0.005). Closed lobe output was zero under nonzero sky. A short budget failed before an exact allocation succeeded. |

The separate smoke entry point rendered three control images in 1.10 s.
Only the smoke route runs the new queue. The other studies are offscreen
consumer fixtures. These results leave relevance-driven gameplay (#131),
hierarchy and prefab composition (#145), cook-to-visible latency (#55) and
full indirect lighting and shadow quality (#74) open.

## Mountain tiles, shadow coverage and renderer selection

Game revision `43c63b44cb6c2139dfed789d027ad4a09a343355` retained the
engine pin `372511fa895abc6aeac4bebdc54c1cd5635c143f`. Each optimized suite
ran twice on the 32 GiB M1 Max with macOS 27.0.1 with limits of 120 seconds
and 4 GiB process RSS. Nine tests per run completed without skips. The
registry now has 41 scoped Level 3, six integrated and three experimental entries.

| Scope | Slowest suite (s) | Peak RSS (bytes) |
| --- | ---: | ---: |
| Heightfield tiles | 0.11 | 34,734,080 |
| Directional shadow coverage | 0.22 | 53,133,312 |
| Technique discovery | 1.15 | 85,131,264 |

- The 5 and 10 metre grids shared a 200 metre edge. After refusing a bad
  neighbour, 41 seam samples and 82 visits across both directions agreed
  with the indexed mesh and floor to within 0.000008 m (limit 0.003 m).
  Passability held along the route. This CPU study excludes presented terrain,
  mixed corners and streamed road transitions (#78).
- At street level, two near-view attempts found zero visible receiver pixels
  on both shadow paths. Moving the receiver and scene together 100 metres up
  isolated the deck. The six-view offscreen comparison then passed at 9, 17,
  12.99, 13, 13.01 and 9 metres. Minimum overlap was 1,050 of 1,281 pixels.
  Bad slices were rejected and the initial mask was reproduced exactly.
  The reference uses separate fixed coverage with the same rasterizer.
  Default street visibility and independent physical lighting accuracy remain open (#74).
- Four vehicle views each exercised a session-local selector. Only matching
  measurements selected scheduled rendering. Missing evidence and changes to
  revision, workload or hardware scope selected the explicitly enabled direct
  path with the expected rejection. All 20 draws matched the direct pixels.
  Timings include readback and validation. No performance ranking, automatic
  rollout or shared simulation selection is established (#132).

The separate regional survey on the same pair visited anchors 20 then 21
and 21 then 20, producing 11 offscreen captures per direction. At 1024 × 576
the survey reported 38 GPU samples with a median of 67.355 ms and p95 of
104.776 ms. These are diagnostic samples. No presented timestamps were
collected and neither core math nor graph presentation qualified.

## Paired replay and presentation checks

Engine `372511fa895abc6aeac4bebdc54c1cd5635c143f` and consumer
`ec62ca6329ce580be015a1d304b32cf91740e288` on M1 Max, 32 GiB, macOS 27.0.1.
The registry now has 42 scoped Level 3, five integrated and three experimental entries.

* `visual_quality_assurance` covers offscreen regression detection. Run
  `python3 Scripts/test-route-captures.py <release-aegis-demo>` for the paired
  eight-frame lab exports and changed pixel control. Run the packaged game
  with `--varsha-quarter-250m --output-dir <fresh>` twice, adding `--save-replay`
  on the first run. Use `--resume-replay <first>` in a third fresh directory.
  `swift Scripts/compare-route-png.swift 1024 576 <first> <second> <names...>`
  matched all eight decoded SDR checkpoints. A repeated name and substituting
  exit for drive failed. Pristine comparisons recovered and both resumed frames
  (exit and restart) matched. The slower driver took 26.66 s (limit 120 s).
  Largest measured process RSS was 270,745,600 bytes (limit 4 GiB), including
  separate checks of individual game and lab processes. No aggregate memory,
  aesthetic quality, display or sustained performance claim.
* `--regional-survey` crossed both ways with 11 samples per leg. All 22
  callbacks arrived but only 21 timestamps qualified. Core math remains open.
* `PresentedGraphTests` passed twice offscreen. With `MR_GRAPH_PREVIEW=1`
  direct and scheduled pixels agreed at widths 640, 512 and 640. Denied resize
  preserved charges and each drain released them. The first display timestamp
  was zero and the following two were positive. The three-frame gate failed.

## Native startup and release preflight

The previous failures remain recorded above. Engine
`372511fa895abc6aeac4bebdc54c1cd5635c143f` and game
`d5a29c597c4335e3253bc98176cfb5a3430f577d` used the same M1 Max,
32 GiB and macOS 27.0.1. Each preview submitted one neutral startup clear
before the measured workload. Both clears reported zero, logged separately.
No scene samples were dropped or retried. The registry now contains 44 scoped
Level 3 records, five integrated capabilities and one experimental capability.

* `core_math` used the optimized game with `--regional-survey --output-dir <fresh>`
  and MR_LANDSCAPE, MR_REGIONAL_VIEWS, MR_MARKET_WALK, MR_MARKET_CONTROLS
  and MR_MARKET_PRESENTATION set to 1. Anchors 20 → 21 → 20, 40 ticks
  per leg, maximum camera step 0.105474 m, 22 positive ordered timestamps
  at 1024 × 576, 21 intervals. Both invalid local budgets recovered.
  The full run took 57.59 s and maximum RSS was 665,911,296 bytes.
  Current-only rendering, no temporal or Metal 4 gameplay claim.
* `render_graph_and_resource_lifetimes` used the optimized PresentedGraphTests
  with MR_GRAPH_PREVIEW=0 twice then 1 once. Three ordered positive timestamps,
  exact direct pixels at widths 640 → 512 → 640, denied resize with retained
  charges and zero reservations after drain. Maximum 0.30 s and 63,766,528
  bytes RSS. This is a scripted budget refusal, not physical OS pressure.

The release preflight on this pair also exercised packaged bookmark replay
(eight exact images and two resumed images), duplicate and altered checkpoints,
device fallback, job saturation, cancellation and drain, and regional ground
tests. Use the optimized VarshaCaptureTests, OwnedJobTests and
RegionalGroundWindowTests with MR_REPEAT_VARSHA=1. Run
`python3 Scripts/qualification-report.py --inventory --engine <engine> --consumer <game>`
to distinguish historical receipts from this pair. The ten foundation records
span six earlier pairs. Requalify each applicable scope together before
collecting [release evidence](../adr/0217-release-evidence.md). A packaged
replay is not a clean installation or continuous interactive soak.

## Outstanding evidence

| Capability | Level | Related issue | Next proof |
| --- | --- | --- | --- |
| `repository.ai_tool_workflow` | 2 | [#90](https://github.com/mehul0810/aegis-engine/issues/90) | A fresh agent must discover supported APIs and produce a reproducible, independently tested game. Registry enumeration alone cannot show this. |
| `ai_programmatic_game_workflow` | 2 | [#90](https://github.com/mehul0810/aegis-engine/issues/90) | Run the recipe through an independent clean build, playable entry, restart and package with verified pins. |
| `native_snapshot_input` | 2 | [#34](https://github.com/mehul0810/aegis-engine/issues/34) | Test real input routing, focus loss, remapping, queue saturation and reconnect in a foreground consumer. |
| `native_snapshot_overlay` | 2 | [#89](https://github.com/mehul0810/aegis-engine/issues/89) | Use the native snapshot overlay through a full menu, scaling, cancellation and focus recovery in an independent game. |
| `skeletal_skinning_and_character_animation` | 2 | [#14](https://github.com/mehul0810/aegis-engine/issues/14) | Bind a reproducible rig, clip and skin to an independent render with reset, contact, deformation and revision evidence. |
| `production_interactive_4k60_m1_max` | 1 | [#5](https://github.com/mehul0810/aegis-engine/issues/5) | Requires a 3840 by 2160 or larger output at 60 Hz, real display timestamps and the sustained repeated production capture profile. |

## Release link regression

On Swift 6.4 the optimized generic sector client referred to private nested metadata
and a Hashable conformance that the linker could not resolve. The release test target
reproduced this in a fresh build. The separate
[link regression](../../Scripts/test-sector-release.py) uses a testable executable
outside the package and compiles the two affected core files unchanged. Run
`python3 Scripts/test-sector-release.py`. The optimized specialization can now reach
the metadata through internal `@usableFromInline` types. No member of the residency
table becomes public. This later fix has no bearing on the earlier qualification pins.

A disposable archive of the same game with a local engine dependency then passed
22 release tests on the default SwiftPM backend, covering the sector window, physics
and static props. All three smoke captures matched the pinned game's PNGs byte for
byte. The game repository and its dependency lock were left unchanged.

## Engine-only changes

The [diffuse volume](../adr/0215-diffuse-irradiance-volume.md) uses a bounded
three-dimensional lattice with one selected receiver per update. The
[contact mixer](../adr/0216-spatial-contact-audio.md) derives stereo gain and pitch
at admission. A synthetic release probe exercised duplicate, obstruction, distance
and recovery controls. Neither addition has an independent gameplay receipt here.


## Additional implementation details

These notes preserve the broader implementation inventory that preceded the
scoped summaries in the [registry](../../CAPABILITIES.json). These paths have
different controls and limitations. Only the workloads in the reviewed table
above earned new Level 3 records.

### `external_game_consumer`

The pinned standalone scene sample exercises a game-owned interaction and version-1 checkpoint across headless processes with opt-in V2 export and rollback. A separate clean-room fixture exercises the street simulation and a candidate scene and asset path.

### `resource_accounting_and_residency`

The native snapshot route shares a bounded estimate ledger across streamed packs, target generations, renderer allocation and submitted readbacks. Selected asset inputs and renderer allocations have limits. Core provides an experimental phase-aware ledger for caller-estimated decode, staging, resident, and in-flight retirement charges, with independent logical-byte and live-lease limits plus aggregate OS/Metal measurements. Asynchronous sector streams can share staging and resident reservations and check the age of optional pressure grants. Opt-in mesh paths charge file decode and registered uploads, track retained resources through Metal completion and shed or restore caller-selected optional detail. A platform-neutral policy produces bounded optional-admission and noncritical-residency recommendations from injected ledger, process-footprint, Metal-allocation, and system-pressure signals. An opt-in macOS monitor combines Dispatch pressure events with a ledger snapshot when the host samples it. The street host exposes opt-in manual single-mesh preview with bounded logical overlap and last-good retention, plus bounded request-to-first-drawable receipts when usable Metal timing is available. The generic scene catalog tracks logical payload and its graph-owned target generations can share a current/peak heap budget. Generic renderers can now reserve planned bytes alongside the target heaps in one residency ledger.

### `axis_aligned_interior_geometry`

The room sample pairs two doorway orientations with collision, navigation and rendering across a rebase. Core can construct a ground-floor room with a doorway in any of its four axis-aligned walls and provide wall rectangles to the lab pedestrian collision path.

### `raw_rgba8_raster`

A bounded regular-file reader loads tightly packed, headerless four-channel 8-bit raster data for caller-specified dimensions up to 1024 on either axis.

### `offline_static_gltf_compiler`

The offline compiler accepts a documented bounded static glTF JSON or GLB subset, including selected embedded material textures and scalar KHR_materials_clearcoat factors, and deterministically deduplicates equivalent cooked material records within each mesh while preserving stable submesh mappings. The opt-in compileMask API writes a separate single-material AEGISMK1 envelope from embedded glTF JSON with straight RGBA8 PNG data.

### `screen_space_contact_occlusion`

The rigid lane projection applies the opaque depth mask to an additive ambient term and checks RGB readback. A Metal pass derives a bounded ambient contact visibility mask and linear view depth from an opaque perspective depth buffer.

### `temporal_reconstruction_and_metalfx`

The rigid lane projection checks mixed HDR history against CPU color and uses MetalFX spatial scaling with a native-size fallback. Static and rigid history feed an opt-in native HDR temporal lab. SceneTemporalSample projects corresponding rigid or deformed points with shared camera math for motion diagnostics. Offscreen references include mixed-scene controls and MetalFX encodes. Serial HDR spatial passes include legacy and Metal 4 MetalFX APIs with an HDR device readback test.

### `bounded_metal_cube_array_upload`

The room samples two probe slots and retains the previous upload on rejection. AegisMetal creates bounded mipmapped RGBA8 cube-array textures from exact-sized faces in Metal slice order, with linear or sRGB interpretation.

### `skeletal_animation_runtime`

An original diagnostic rig checks five facial weights against offline synthetic vowel timing and Metal readbacks during articulation changes. Core validates skeleton hierarchies and four-lane skin bindings, crossfades same-rig local poses with a caller-supplied weight, evaluates poses into skinning palettes, and provides a local-space two-bone reach solve and monotone position segment sampling. Compatible rigid clips support bind-relative transfer. The rig check compares recovered poses and preview seeks with continuous playback. Facial sampling accepts absolute PCM frames and an articulation weight. An accepted-tick cursor delivers ordered, bounded markers across loops and retains its high-water mark on rollback. The snapshot route checks invalid clip recovery, 72 GPU positions against CPU skinning, two route-owned clips blended at nine weights and a return to the initial pose. Matched rest-pose renders isolate the deformation. Two 32-tick sessions passed offscreen.

### `production_physics`

Integration covers a cooked room floor, capsule traversal and recoverable Swift body admission only. Experimental Jolt worlds support primitive and cooked collision, virtual capsule traversal, post-step contacts, four-wheel raycast vehicles, swing-twist ragdolls with local pose blending, authored fracture and compliant props. Optional box detail and sector streaming share a sample pressure plan. An opt-in coordinator accepts synchronized GPU, CPU, storage and thermal inputs and offers adjacent renderer ranks with caller-owned overlap reservations. Adaptive workers and pre-funded scratch overflow are opt-in. Point traces can exclude one live body, and wind-relative vehicle loads are available as caller-applied impulses.

### `production_asset_pipeline`

The native room integrates repeat Blender export, static compilation, material checks and failed reload retention. A bounded static glTF/GLB subset, experimental binary mesh formats, matched synthetic reports, and one Blender-exported synthetic storefront fixture form an initial asset pipeline.

### `specular_image_lighting_and_reflections`

The room renders a full-view planar reflection with CPU column reversal and checks the wall silhouette. Benchmark references evaluate prefiltered and analytic directional estimators, an image-weighted proposal, and arbitrary-HDR alias MIS estimators against numerical controls. A frozen held-out smooth-metal gate compares NDF-GGX with view-aware visible-normal GGX MIS against an independent Double hemisphere oracle. PlanarReflectionView supplies an experimental mirrored projection and clip plane for local geometry.

### `gpu_visibility_and_lod`

An opt-in fixture compares disk-backed geometry pages and whole-mesh LOD with scan and indexed submission. A separate rebase check covers repeated panels. The room compares a Metal two-sphere visibility mask, indexed CPU culling and CPU-selected geometric levels with direct draw references. The lab has opt-in CPU frustum references for selected static street instances and generic registered meshes; the generic snapshot renderer also selects among game-authored mesh levels using a bounded screen-space geometric-error policy. One camera can opt into V1 LOD hysteresis with 10% headroom for coarsening and immediate refinement. Generic direct and scheduled passes can reuse a renderer-bound CPU camera index for up to 65,536 instances, with scan fallback and a reported path flag.

### `rigid_motion_vectors`

A fixed synthetic vehicle fixture validates rigid-object motion vectors against a projection oracle. Explicit snapshots pair rigid poses by lifetime ID and reject stale mesh versions. A package-only offscreen pass projects registered mesh motion, rejects current depth ties, and tests prior actor identity and sampled depth with a bounded packed history format. The optional mixed output also projects static motion and validates prior static face visibility with strict or conservative subpixel sampling in packed and exact-depth modes. An opt-in two-command mode tests the mixed vectors with same-queue overlap. The snapshot route consumes live projected motion for a seven-pixel history blend after graph resolve. It checks projected displacement, cuts, rebases, resize resets, newly exposed background and final bytes against a pinhole reference. Two 32-tick sessions passed offscreen.

### `hardware_adaptive_quality`

The snapshot route uses measured Metal allocation to reduce and restore its target size under controlled load. Interactive native labs request 30, 60 or 120 FPS using active display, power, thermal, memory, CPU, GPU and presentation feedback. A separate advisor checks measured profiles against the active display and caller budgets. Optional work uses a memory pressure policy. Opt-in native exposure metering adjusts Metal sample counts under thermal, power or working-set pressure.

### `gameplay_sdk_and_audio`

The public RuntimeProbe client connects a physics contact to a gameplay rule and a nonverbal gate cue through phased events. AudioCueMixer mixes up to 16 resident mono voices into stereo PCM with bounded pull sizes, priority admission and teardown. The client checks duplicate rejection, invalid-pull recovery and exact replay. It also exercises prefabs, timeline cues, localized captions and local peers.

## Foundation release inventory

The ten-scope preflight returned 1 on the native startup pair. Each scope
reported both different pins and a missing release dossier. The opt-in
lifecycle run passed ten capture and restart cycles with eight views per cycle.
These were short offscreen sessions. Reproduce the inventory with

```sh
python3 Scripts/qualification-report.py --inventory \
  --engine 372511fa895abc6aeac4bebdc54c1cd5635c143f \
  --consumer d5a29c597c4335e3253bc98176cfb5a3430f577d \
  --release-scope engine_lifecycle --release-scope fixed_step_simulation_clock \
  --release-scope resource_accounting_and_residency --release-scope job_system \
  --release-scope entity_component_system --release-scope platform_capability_detection \
  --release-scope bounded_checkpoint_store --release-scope large_world_position_math \
  --release-scope generic_world_streaming --release-scope static_mesh_and_material_pack
```
