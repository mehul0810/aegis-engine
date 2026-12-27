# ADR 0132: Offline Metal library for generic scene snapshots

**Status.** Proposed packaging contract for issue #32. At base `2e76b776c2fdcb9894ed4ce06ace5219d93b52ba`, the offline builder and tests emit the merged loader's ABI 3 and match its independently pinned source and library digests. The renderer accepts an explicit consumer resource bundle for staged selection; construction still defaults to source compilation, and this change adds no packaged artifact to AEGIS.

## Build and artifact identity

Run `python3 Scripts/snapshot-metallib.py build <new-directory>` with an installed Xcode Metal compiler. The parent directory must exist. The builder copies the exact reviewed bytes of `Shaders/Geometry/Street.metal` to a fresh build directory, gives the compiler fixed relative paths and a fresh module cache, then publishes the completed directory in one rename. An unsuccessful compile can be retried with the same destination. The existing all-shader AIR compilation check serves a separate CI purpose.

The single-source Metal driver compiles and links with `-target air64-apple-macos14.0 -std=metal3.1`. This selects a GPU intermediate representation and deployment floor for an arm64 macOS 14 consumer. Pin the Xcode build, SDK build and Metal compiler version in the release build environment. A toolchain change requires two clean builds and a new reviewed library digest before updating the package pin.

The proposed package uses two fixed resources.

| File | Contract |
| --- | --- |
| `SceneSnapshot.metallib` | One library built from the pinned source. The output limit is 8 MiB. The builder reports its SHA-256 for independent pinning. |
| `SceneSnapshot.json` | Canonical UTF-8 JSON with sorted keys, two-space indentation and a trailing newline, limited to 4 KiB. Schema 1 records the reviewed shader ABI, target, MSL version, source digest, filename, byte count, library digest and required entry points by stage. See the version history below for the current ABI. |

## Consumer-owned opt-in resources

An application can copy the pair into its own SwiftPM target resource directory at `Geometry/Precompiled` and declare `.copy("Geometry")` for that target. It opts in with `SceneSnapshotRenderer(..., shaderLibraryMode: .bundledWithSourceFallback, shaderLibraryBundle: .module)`. The engine looks for the library and sidecar in that consumer bundle, but always reads its fallback `Street.metal` from AegisMetal's module bundle. `.source` remains the initializer default. Existing consumers that stay on source mode need no change; an opt-in consumer must pin a revision that contains this API.

`Scripts/test-snapshot-metallib-consumer.py --base-revision <verified-main-sha> --engine-revision <full-sha>` requires the caller to fetch and verify live `main`, supply that exact base, and make it available as an ancestor of both local `origin/main` and the tested revision. It reads only regular-file blobs from the committed `Samples/PinnedScene` tree at that base; local edits, symlinks, untracked files, and build caches are ignored, while committed symlinks and cache directories are refused. A fixture check covers dirty manifests and sources, untracked files, a 65 MiB sparse `.build` cache, and local and committed symlinks. The probe verifies the predecessor `PinnedScene` URL, identity and revision, then patches only a disposable copy to the exact remote commit under test. It stages the pair in the executable target and declares `.copy("Geometry")`, which preserves `Geometry/Precompiled` under the macOS SwiftPM bundle's `Contents/Resources`. The probe relocates the whole SwiftPM build directory and runs its executable outside the working directory. It exercises valid, missing-library, missing-sidecar, digest-mismatch, and ABI-mismatch states. No generated library or modified sample package is written to the repository. On a Metal device, it compares byte-exact 64 × 64 single-view synthetic source and staged frame readbacks and records process-to-readback and renderer-construction timings. This is relocated SwiftPM executable evidence on one host, not release-app or device qualification.

The build pins the entire shader source conservatively. Review every source-digest change. Bump the shader ABI for incompatible changes to entry points, buffer indices, layout/stride, resource types or stage interfaces. Review host-only changes under the same rule, including the camera and instance records in `SceneSnapshotSubmissionPlan.swift` and encoded bindings in `SceneSnapshotRenderer.swift`. A symbol/stage check cannot establish buffer-layout compatibility.

ABI 3 records the whole `Street.metal` library after ABI 2: the shared MSL `Camera` record gained a trailing `textureFootprintScale` vector for the footprint-aware sampling path. `StreetRenderer.Camera` supplies that field. The nine selected scene-snapshot entry points retain their existing names, stages, resource indices and types; the generic scene-snapshot CPU camera record still supplies only the prefix used by those selected functions, which do not call the footprint helper. This source-level ABI bump does not prove the full constant-buffer layout, pipeline or rendered-frame parity; those remain consumer acceptance gates.

The merged isolated loader obtains a separately reviewed ABI, source digest and library digest. It reads bounded regular files into owned bytes, validates the sidecar against those pins, and gives the same library bytes to Metal. This increment adds an explicit consumer-bundle parameter and verifies that missing or incompatible resources compile `Street.metal` from AegisMetal, even when the consumer bundle contains a decoy shader. Source compilation remains the default, and staged selection is not enabled by renderer startup.

## 2026-12-13 ABI 5 emissive-material binding

ABI 5 adds the per-material emissive radiance at fragment buffer 7 to the generic snapshot material entry points. ABI 4 artifacts fail the manifest check and use the engine's current source fallback; consumers that opt into a precompiled library must rebuild and replace both the library and its sidecar together. Source mode remains the default. The selected function names did not change, and the new binding adds no pipeline variant.

The source digest is `0d4c93f8db0ed14ab351d66803099739840cc6b30dccc676962dfeed4cb02d74`. The independently rebuilt library is 1,065,516 bytes with SHA-256 `d7e5bd92d53d2cda7e75f3eb6eefb207789502bef2cea355d8d71776f6fd1c77`. Rebuild it with `python3 Scripts/snapshot-metallib.py build <new-directory>` and verify against the loader pin. The focused checks below compare actual source and staged Metal readbacks on the pinned consumer. They do not establish representative visual quality or production performance.

On 2026-12-13, `python3 Scripts/test-snapshot-metallib-consumer.py --base-revision 990dbaa0dd80c7b0bed31763385c8da622b4a22a --engine-revision ea680a9814058b0c4357ebf1607e17b3bfbcf7ba --repetitions 3` resolved the exact pushed engine revision in a disposable consumer built from predecessor sample revision `20936ba96da5ccc5ba1ea88fd12b5bd8b42d1194`. On arm64 macOS 27.0.1 with Apple M1 Max, three 64×64 BGRA8 sRGB source/staged frames matched byte-for-byte (SHA-256 `5b057ab0da42fd6227c2763eeca131e6bbc3d7431fcf618cd89a7c408ba38f87`) and contained visible emissive pixels. Missing library, missing manifest, digest mismatch, and ABI mismatch each selected the source fallback and produced matching emissive readbacks. Median renderer construction was 3.527 ms for source mode and 3.957 ms for staged mode; these one-frame measurements are not a performance qualification.

## 2026-12-13 ABI 6 layered-material bindings

ABI 6 adds scalar clearcoat factors at fragment buffer 8 to the selected generic snapshot material entry points. ABI 5 artifacts are rejected by the manifest check and use the engine's source fallback. This preserves current rendering while an opt-in consumer rebuilds and replaces the library and manifest together. Source mode remains the default. The selected symbols and pipeline count are unchanged.

The source digest is `211a000cbd386f7a5f7a10265249385563d38ed01020493342bdd128a9e13d59`. A clean local build produced a 1,128,284-byte library with SHA-256 `b180838a0f038251009369d2e0435725f151f2c1589267561921536efb0889bc` for target `air64-apple-macos14.0` and MSL `metal3.1`; the loader and builder pins match this manifest. Source/staged rendering parity for the new coat binding still requires a Metal-device consumer run. Shader compilation and manifest checks alone do not prove buffer-layout or visible-output parity.

## Reproduce the isolated checks

Run these checks from the checkout root on a Mac with the Metal toolchain installed.

```sh
work=$(mktemp -d)
python3 Scripts/test-snapshot-metallib.py
python3 Scripts/snapshot-metallib.py build "$work/library"
# ABI 3 pin from the 2026-12-05 reproducibility check below.
pin=d490dfb163e9e13b71cba351b2f2aaaf4ff1fe80b7a9ac1d320c13b0682e6151
python3 Scripts/snapshot-metallib.py verify "$work/library" --expected-sha256 "$pin"
xcrun --sdk macosx swiftc -j 2 -target arm64-apple-macos14.0 \
  -module-cache-path "$work/swift-cache" Scripts/probe-snapshot-metallib.swift -o "$work/probe"
python3 Scripts/snapshot-metallib.py verify "$work/library" --expected-sha256 "$pin" \
  --device-probe "$work/probe"
```

The offline verifier requires Python only and uses fixed filenames. The optional probe is a headless test executable. It opens the library by URL on the selected Metal device, resolves the two vertex and seven fragment entry points used by the generic renderer, and checks their stages. Device absence fails a requested probe.

| 2026-12-03 observation | Result |
| --- | --- |
| Build host | arm64 macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), macOS SDK 27.0 (26A425), Apple metal 32023.921 |
| Tool availability | `xcrun --sdk macosx metal` compiled and linked directly. Lookup for a separate `metallib` executable failed. |
| Rebuild tolerance | Zero byte differences for both files across two relocated builds with fresh caches. Library size 837,976 bytes. The earlier ABI 1 library pin was `63d74ac37f4b663a6a008d1c0fc5b32398f367ae6795ee9cb012fc22dd75c56b`. |
| Device access | The sandbox reported no Metal device. With host device access, Apple M1 Max opened the library and resolved all nine required functions with matching stages. |
| Negative controls | The CLI suite rejects missing, oversized and malformed resources, incompatible manifest fields, a changed library with a rewritten digest, and unreviewed shader source. Missing tools leave no partial output. |

The 2026-12-03 table records the earlier ABI 1 build. The sampler-bearing scene-snapshot entry points selected after issue #58 require ABI 2; the historical ABI 1 digest is not a valid pin for the current builder.

| 2026-12-04 ABI 2 reproduction | Result |
| --- | --- |
| Build host | arm64 macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), macOS SDK 27.0 (26A425), Apple metal 32023.921 (metalfe-32023.921.6). |
| Artifact | Schema 1, shader ABI 2, 878,760 bytes, library SHA-256 `f41a3995a8fd8241d98111f059bafb5c19725fc56be6c9e1ef0635612927e8f3`; source SHA-256 `d17857f935441a2e5c1015d58d41ddd83b9571de50e1f355fc61f1c123839d5a`. |
| Rebuild and device probe | The six CLI checks passed with identical bytes across relocated builds. The optional probe loaded all nine selected functions on Apple M1 Max. |

| 2026-12-05 ABI 3 reconciliation | Result |
| --- | --- |
| Build host | arm64 macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), Apple metal 32023.921 (metalfe-32023.921.6) from the installed MetalToolchain v27.1.266. |
| Artifact | Schema 1, shader ABI 3, 900,108 bytes, library SHA-256 `d490dfb163e9e13b71cba351b2f2aaaf4ff1fe80b7a9ac1d320c13b0682e6151`; source SHA-256 `7058eeffc8ed33fcfc4edf101582bb803c8fc220bac76f55246b8ef4bd935556`. |
| Rebuild and verification | Two relocated cooks produced identical library and manifest bytes. Positive offline verification passed against the loader's independent library pin; changing one library byte and rewriting the manifest digest was rejected. The standalone probe compiled, but could not run because no Metal device was available in this environment. |

| 2026-12-06 macOS 26 target update | Result |
| --- | --- |
| Build host | arm64 macOS 27.0, Xcode 27.0 (27A266a), macOS SDK 27.0, Apple metal 32023.921. |
| Artifact | Schema 1, shader ABI 3, target `air64-apple-macos26.0`, 900,860 bytes, library SHA-256 `a8d6825985d07879c166a9918d75051dc6dab611ab84e061088ae87d42c2f9a9`; source SHA-256 remains `7058eeffc8ed33fcfc4edf101582bb803c8fc220bac76f55246b8ef4bd935556`. |
| Verification | Offline verification passed against the loader's independent pin. The six CLI tests rebuilt identical library and manifest bytes in a relocated checkout. This verifies the target artifact on macOS 27; runtime on macOS 26 remains untested. |

| 2026-12-05 relocated consumer probe | Result |
| --- | --- |
| Tested engine revision | `3bd9ad2101894baea36204dcd0bc3fc9fa258a5f`, based on `2e76b776c2fdcb9894ed4ce06ace5219d93b52ba`. |
| Host | arm64 Apple M1 Max, macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), Apple Swift 6.4 (swift-driver 1.168.6), macOS SDK 27.0 (26A425). |
| Dependency and relocation | The predecessor pin was `20936ba96da5ccc5ba1ea88fd12b5bd8b42d1194`; the disposable package resolved the exact AEGIS URL, identity and tested revision. SwiftPM packaged `.copy("Geometry")` under `Contents/Resources`; the relocated executable ran `--inspect` from an unrelated empty working directory. |
| Selection and fallback | The valid source and staged paths rendered on the device. Missing library, missing sidecar, changed library digest, and ABI 2 sidecar each selected the classified source fallback and matched the source readback. The consumer bundle included an invalid `Street.metal` decoy; engine-source fallback also passed a direct loader test. |
| Frame parity | Three alternating source/staged pairs produced byte-identical 64 × 64 single-view BGRA8 sRGB frames. Each contained rendered pixels; readback SHA-256 was `3a9a938457ac636cfedf52434de36d9f7672be29b1d163f825ab261cdcd7847c`. |
| Process-to-readback milliseconds | Source: samples `52.14, 50.44, 49.85`, median `50.44`. Staged: `50.59, 50.69, 49.05`, median `50.59`. |
| Renderer construction milliseconds | Source: `4.41, 3.59, 3.40`, median `3.59`. Staged: `3.89, 3.77, 3.55`, median `3.77`. |
| Separate earlier invocation | On the same host and source, an earlier three-pair run had source process/constructor samples `361.25/301.51, 51.62/3.59, 50.32/3.51` ms and staged `104.80/56.13, 50.97/3.81, 49.55/3.64` ms. These values are retained as a separate run, not combined with the final sample. |
| Timing interpretation | Three observations per path in each invocation. The first invocation showed large initial process or driver warm-up effects. Process-to-readback includes process launch, device selection, renderer construction, one frame and termination; driver caches may persist. These medians are not a performance result or device qualification. |

## 2026-12-05 standalone signed Release app

A disposable arm64 PinnedScene Release app used AEGIS revision `216d2ecd064fc58c13c17732368a157e438609d0`. The ABI 3 pair was staged under `Geometry/Precompiled` before the sample packager ad-hoc signed the app. Strict signature verification passed for the moved app and three separately signed fallback copies. `Bundle.main` and the nested resource URLs resolved within each moved app.

The build-tree-unavailable smoke and the Apple M1 Max GPU run were separate. The first moved only the app and ran while the original SwiftPM build-tree path was unavailable. The GPU run occurred after that build tree had been restored.

| Probe | Result |
| --- | --- |
| Build-tree-unavailable smoke | `--inspect` and `--play-check` passed. No Metal device was available in this smoke, so it proves packaging and resource lookup only. |
| M1 Max GPU readback | The valid source and bundled paths, plus missing-library, digest-mismatch, and ABI-mismatch fallback copies, selected the expected mode and rendered 484 colored pixels. All 64 × 64 single-view BGRA8 sRGB readbacks matched SHA-256 `3a9a938457ac636cfedf52434de36d9f7672be29b1d163f825ab261cdcd7847c`. The receipt does not record the OS or toolchain. |
| Matched warm timings | Five alternating measured pairs after one warm-up pair. Source/bundled process-to-readback medians: 52.316833/54.469875 ms; renderer-construction medians: 2.948/3.122875 ms. This sample did not demonstrate a speedup. |

## 2026-12-05 same-run build-tree-unavailable GPU verification

The signed Release app from AEGIS revision `216d2ecd064fc58c13c17732368a157e438609d0` was rerun headlessly on Apple M1 Max, macOS 27.0.1 (26A434). Across five separate invocations, the app's original isolated SwiftPM build-tree path was absent before and after each run, strict signature verification passed, and that build tree was restored afterward. The in-app resource bundle was checked for each case.

| Case | Selection | Readback |
| --- | --- | --- |
| Source | `source` | 484 colored pixels; SHA-256 `3a9a938457ac636cfedf52434de36d9f7672be29b1d163f825ab261cdcd7847c` |
| Valid bundled library | `bundled` | 484 colored pixels; same SHA-256 |
| Missing library | `missing` | 484 colored pixels; same SHA-256 |
| Digest mismatch | `mismatch` | 484 colored pixels; same SHA-256 |
| ABI mismatch | `abi-mismatch` | 484 colored pixels; same SHA-256 |

These are separate selection/readback runs, not timing measurements. They establish one-view synthetic parity for this signed app and host only.

## Next acceptance gate

The signed-app smoke and GPU run now cover relocation and same-run GPU selection/readback with the original SwiftPM build tree unavailable. A clean Mac without developer tools remains untested; verify there, including macOS 26, before making a deployment-floor claim.

Expand the readback comparison to the existing two-view snapshot workload and its geometry/color checks. On the same device, OS, formats, scene, poses and dimensions, require exact visible pixel bytes for deterministic SDR source and staged paths, excluding row padding. Report the first differing coordinate/channel and maximum channel delta on failure. HDR and other device/OS combinations need separate results. A one-view synthetic parity check on one host is narrower evidence.

Measure repeated renderer construction and first completed frame separately, and add clean-process repetitions with sample counts, milliseconds at p50/p95, run-to-run spread, OS/device/toolchain and cache conditions. A fresh process may reuse a driver cache. Timing is observational until paired runs establish noise and a defensible threshold; the initial process-to-readback and constructor timings do not qualify performance.

## ABI 7 and strict packaging (#32)

The shader now carries an eye-relative varying. All nine selected entry
point signatures are unchanged from c85069d. Rebuild the entire pair with
the pinned source and verify it before packaging. On a nonempty scene,
the `requiredShaderLibraryBundle:` renderer initializer refuses missing,
incompatible or damaged artifacts with `resourceAllocation` and has no
source URL for runtime compilation. Empty scenes need no library. Use
`.bundledWithSourceFallback` explicitly for development comparisons.
Existing callers retain their original selection. Each renderer owns its
device and caches matching material pipelines during construction.

Use the command above with `--repetitions 5`. The probe builds release,
alternates source and staged process order and requires byte-identical
64² frames. Damaged resources must first fail strict initialization,
then match the reference via explicit development fallback. Timings
include first construction and a second instance on the same device
while the first lives. The process interval includes both. Preserve the
median, nearest-rank p95 and range. A fresh process may reuse driver caches.

## ABI 8 and rain exposure

Snapshot fragment buffer 2 keeps its existing layout. The first vector's
second component selects no atmosphere (0), uniform wetness (1), or mapped
wetness (2). In mode 2 the mapped material reads linear alpha from the
existing metallic-roughness lookup. Zero shelters the surface and one
preserves its full response. Unmapped surfaces and missing maps have full
exposure. This modulates both the substrate and the optional water film.
Older callers keep their original behavior. Rebuild both files together
because an older library would silently ignore authored shelter.

## ABI 9 and optional precipitation

The library includes `street_rain_vertex` and `street_rain_fragment`.
Rebuild the artifact pair even for callers that leave precipitation off.
The renderer only creates the additional pipeline when the caller reserves
a positive streak budget. That opt-in also requires the library for empty
mesh lists. The rain draw runs last inside the existing opaque encoder.
It reads depth before the attachment is discarded, writes no depth and
blends RGB only. This avoids an additional depth store or full-size target.

## ABI 10 and wet highlights

The fourth local-light vector keeps the spot inner cosine in x. The yz
components now store panel half-size in metres (zero for point and spot).
The w component selects XY (0) or XZ (1). This keeps the 32-light limit
and 2,080-byte maximum payload. Rebuild both resources together. The old
library would silently treat a requested rectangle as a point.

## ABI 11 and transparent composition

The library adds `street_glass_vertex` and `street_glass_fragment`.
Rebuild both resources. The optional glass draw uses premultiplied RGB
over opaque depth, then foreground rain uses straight alpha. Both test
depth without writing it, preserve target alpha and share the opaque
encoder. A single coplanar sheet avoids ordering arbitrary transparent
meshes. The caller must place rain in front of the glass. The rain
viewport vector's zw fields now carry X/Z drift in metres per fall.
Zero keeps the previous vertical path. Both effects require explicit
budget opt-in and count against the total draw limit.

## ABI 12 and diffuse bounce panels

Rebuild the library and manifest together. The environment header's mode
now stores the atmosphere mode in the low two bits and a panel count in
the upper bits. The first two vectors and four vectors per light retain
their size. Up to twelve pairs follow the last packed light. Each pair
holds a local center and half-width, then linear outgoing radiance and
half-height. The maximum per-view fragment payload is 2,464 bytes.

Only opt-in PBR snapshots use these rectangles. They face +Z, so rays
that can hit them always travel toward decreasing Z. Stable ascending
world Z therefore permits far-to-near coverage blending without sorting
at each fragment. Overlapping coplanar panels use submission order.
The CPU samples at most 12 × 32 selected light contributions per view,
including off-camera lights illuminating panels. The shader examines at
most 12 panels per fragment. No history buffers or extra draws are needed.

## ABI 13 and bounded sunlight blockers

The optional PBR snapshot path accepts up to 16 authored opaque boxes. The
renderer transforms their corners into view-local metres and filters by
layer. It rejects collapsed or unrepresentable bounds. The fragment shader
intersects a ray toward the directional light with each active box and
attenuates the direct sunlight term. This approximation leaves local lights
and indirect illumination alone. Empty submissions preserve the original
lighting path.

The header's second scalar uses bits 0–1 for atmosphere, 2–5 for panel
count and 6–10 for blocker count. Two float4 rows per blocker follow the
panel rows. At most 186 rows (2,976 bytes) are bound in slot 2. The renderer
also accepts seven additional raster-only parallel glass panes. They use the
existing sheet pipeline, ordered far to near for each camera, with one
budgeted draw per visible sheet. The trace reference still uses one sheet
and tests actual triangles for visibility.

The shader source and compiled library pins advance together. Two independent
builds under the same Metal toolchain produced byte-identical libraries. Old
packaged shaders require a rebuild and a new manifest. Source compilation
remains the default. The snapshot, ABI and [house](../development/courtyard-house.md)
checks cover admission, binding and opt-in lighting. No release artifact is
published by the sample.

## ABI 14 and optional raster skylight

A view may supply a bounded scene-linear zenith and ground gradient through
`SceneAtmosphere.Skylight`. Fog color and density remain independent. Bit 11
in the second header scalar selects two additional float4 rows after the
visible blockers. The shader masks the five blocker bits before locating the
gradient. Slot 2 is at most 188 rows (3,008 bytes). Existing callers omit the
gradient and retain the previous ambient response. Rebuild packaged libraries
and manifests together for ABI 14.

The snapshot PBR path reuses the analytic environment approximation. Nearby
boxes attenuate indirect illumination, wide overhead boxes approximate shelter
and their undersides occlude sky on clearcoat reflections. Only the
strongest coverage contributes at overlaps. These proxies have no reflected
surface color and can miss detailed geometry. The separate triangle tracer
does not consume the raster skylight. Tests cover invalid endpoints, the
maximum panel and blocker counts, a known linear-light value, a ceiling and
recovery of the original fallback.

### ABI 14 texture gradients

The snapshot fragment for textured metallic-roughness materials with only
a base colour map now evaluates the UV footprint on the current primitive,
using the same interpolation helper as the skinned path. The previous
implicit gradients produced different HDR bytes around thin overlapping
leaves on a repeated [Courtyard House entrance cut](../development/courtyard-house.md).
The change keeps the same functions, vertex outputs, textures, constant
buffers and sampler bindings. The fragment interpolates the existing UV
output explicitly. The ABI remains 14. Rebuild the optional library with
the updated source and verify against the current loader digest. Older
artifacts fail identity validation and use the existing source fallback.

## ABI 15 and opt-in snapshot surfaces

Two additional fragment functions serve package-only mesh choices. Existing
public initializers keep their standard response and asset files are unchanged.
The loader and offline builder pin both symbols. Rebuild optional libraries
with the matching manifest. ABI 14 artifacts use the usual source fallback.

* A textured, nonmetallic scalar PBR submesh may use the existing 129-row
  diffuse profile at fragment slot 9. Only direct diffuse lighting spreads.
  The inline constant binding is 2,064 bytes. No persistent GPU map is added.
* A single convex glazing mesh uses scalar absorption at slot 1, the same
  scene lighting and premultiplied blend as the planar glass pass, and
  read-only opaque depth. It must have one material, one submesh and at most
  one visible instance. The author supplies outward normals and a shell
  with non-overlapping front faces from exterior viewpoints. The renderer
  rejects invalid absorption, extra shells, and a bounding sphere touching
  any visible parallel sheet. Separated layers sort far to near along Z.
  This conservative test can reject disjoint shapes. It does not enable
  general intersecting transparency or change tracing.

The [Courtyard House](../development/courtyard-house.md) opts in. The
snapshot renderer tests exercise a grazing light with channel-dependent
diffusion and a glass layer with a blue reflection in front and behind it.

### Mapped material replay

The hosted 960 × 540 Courtyard replay detected a reset mismatch at (545, 213)
on the rear timber screen. The mapped fragment still inferred texture
footprints from neighbouring fragments. It now computes the UV gradients
on the current triangle once for colour, metallic-roughness and normal
sampling, as the skin path already does. Entry points, vertex outputs and
bindings are unchanged. ABI 15 still applies. Rebuild the optional library
against the updated source and library pins. The whole-frame byte equality
check remains the regression test.

## ABI 16 and optional vertex interpolation

A rigid snapshot can change mesh identifiers but cannot interpolate the
geometry at a pose boundary. The [driver lab](../development/interaction-lab.md#hinged-driver-door)
measured a 48.33 mm single-tick jump at a planted ankle with nearest-pose
selection. For authored keyframes with common topology, the renderer now
binds a second resident vertex buffer and blends positions and normals.
This keeps the existing mesh and frame leases. It avoids per-tick mesh
generation, uploads and a second draw for the same body.

1. Author the same triangles in the same corner order with matching UVs
   and material partitions. If each frame was indexed separately, call
   `SceneMesh.alignedVertexFrames(_:)` on 2–32 poses. It preserves every
   vertex split and rejects a union beyond the per-mesh vertex limit.
   Authors remain responsible for semantic correspondence, avoiding
   inversions and reviewing intermediate shapes.
2. Register both meshes in the same renderer. Pass the next ID as
   `vertexTarget` to `SceneRenderMesh(identifier:mesh:vertexTarget:)`.
   Each source reads only its direct target. A segment uses source
   materials and the larger endpoint radius for culling. Normal maps,
   special surface responses and LOD selection on a blend source are
   outside this path.
3. Use `instance.blendingVertices(by: weight)` with a finite value in
   0...1. Supply the displayed weight independently of the rigid pose
   interpolation alpha. A nonzero weight needs a registered target.
   The offline tracer and rigid reprojection path reject weighted instances.
   No deformation motion vectors or temporal reconstruction are implied.

The new `street_snapshot_vertex_blend` entry uses vertex slot 3 for the
target and the previously unused origin W for the weight. Normal cancellation
falls back to the source normal. Static pipelines and their bindings stay
unchanged. Rebuild the optional library and manifest together with
`Scripts/snapshot-metallib.py`. ABI 15 artifacts follow the existing
source fallback policy. Required-artifact mode rejects stale bundles.

### Serial opaque temporal consumer at ABI 16

The opt-in `SceneSnapshotRenderer.encodeTemporal` path pairs the last
completed snapshot with the current one on a dedicated HDR scaler. It uses
the existing separate velocity shader, so the snapshot library ABI stays
at 16. The renderer supplies both vertex pairs and weights. Only the
same registered mesh or a direct target edge in either direction with
matching materials can reuse an instance's history. A mismatch discards
history for the whole view. This favors bounded storage and a predictable
reset over inferring correspondence between unrelated meshes. The
[boarding check](../development/interaction-lab.md) records the depth
tolerance, exclusions and offscreen test conditions. The offline tracer
and standalone rigid snapshot path retain their previous limits.

### Optional depth reactivity

For serial opaque HDR reconstruction, compare the previous depth at the
motion-reprojected raster sample against the camera prediction of the
current point's previous depth. Remove current jitter and add previous
jitter before the nearest-texel lookup. Mark invalid, off-image and reset
samples reactive. Use a fixed 0.0002 projected-depth tolerance for this
experiment. It can miss small depth changes or over-reject moving surfaces
with axial displacement. MetalFX decides how to use the mask.

One R8 mask and one depth32 texture suffice because the compare dispatch
precedes the depth copy on the same tracked command. Reuse requires
completed submission. The optional path needs macOS 14.4 and a compatible
scaler. It does not change the caller-supplied mask path, default
initializer or snapshot library ABI. See the [matched native comparison](../development/interaction-lab.md#boarding-reveal-reference).

### ABI 20 indexed snapshot motion

[ADR 0268](0268-snapshot-motion-depth.md) supersedes the separate projection
shader for opaque snapshots. ABI 20 requires `street_snapshot_motion_vertex`
and `street_snapshot_motion_fragment`. Rebuild the library and sidecar as a
pair. Older artifacts use source fallback when permitted. Required-library
mode rejects them. The macOS 14 target and the public Swift API are unchanged.

### ABI 21 posed shadow receivers

[ADR 0269](0269-snapshot-skin-shadow.md) adds
`street_snapshot_receiver_material`, `street_snapshot_receiver_textured`
and `street_snapshot_receiver_mapped`. They extend the corresponding
standard PBR bindings with a light matrix at fragment buffer 3, parameters
at buffer 4 and a depth map at texture 3. Existing fragment bindings are
unchanged. The skin initializer still compiles from source. The shared
library inventory includes the new functions. Rebuild the optional
macOS 14 library and sidecar together. Required-library mode rejects
older pairs. The opt-in fallback mode can use the bundled source.

### ABI 22 planar specular response

[ADR 0288](0288-planar-specular-response.md) adds a view-wide table
after any diffuse rows in fragment buffer 2. Bit 14 in the flags lane
announces 30 extra float4 rows. The largest payload including all optional
rows is 3,632 bytes. The 21 function names, Metal 3.1 language version and
macOS 14 floor remain unchanged. Rebuild the optional library and sidecar
together. A required library with the older layout fails admission.
Source compilation remains the default and the opt-in fallback.
