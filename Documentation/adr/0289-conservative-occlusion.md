# ADR 0289: Conservative occlusion for indirect camera draws

## Decision

For [#9](https://github.com/mehul0810/aegis-engine/issues/9), keep depth
rejection optional. The center of a projected sphere can be hidden while
an edge is visible. A near surface can also extend in front of a wall.
Test the entire projection of an enclosing box and the closest possible
depth before discarding a camera instance. Keep the independent light
frustum for shadow draws. The existing CPU scan, index and LOD policies
are unchanged.

## Conditions for reuse

Supply finite, conservative world-space bounds for opaque geometry and
enough capacity in each batch for every eligible instance. The direct
`GPUCullPass.encodeHiZ` caller owns a complete standard-Z max pyramid,
the exact full viewport and view projection that generated it, depth
freshness, command ordering and resource lifetimes. Never overlap its
storage with a writable output, including through separate mappings of
the same memory. The pass rejects detectable texture and buffer aliases.
Use ordinary frustum culling for reversed depth, different viewports,
unsupported inputs, changed coverage or invalid history.

The V2 renderer uses a completed pyramid only for the same camera and
a matching nonzero occluder revision. Change the revision on any change
to depth coverage. Invalidate it at a cut. A rejected frame cannot
supply history. A missing matching depth kernel falls back to the current
frustum kernel. Production measurements check that depth culling actually
ran after the warmup. No command uses the freshly generated pyramid to
reject draws earlier in that same command.

## Numerical and packaging contract

Keep each frustum plane's source row magnitudes alongside its normalized
equation. In the CPU and GPU tests, allow rounding uncertainty proportional
to the original terms, including cancellation in the far plane. The
12 × float4 argument uses versioned kernels. Rebuild the production library
with `python3 Scripts/compile-production-metallib.py --out DIRECTORY`.
The default target remains macOS 14. The build-owned library must match
the seven pinned shader sources, declared size, digest, compatible macOS
deployment target and current culling entry points. The manifest checks
compatibility and integrity. Distribution must establish origin separately.
V2 can still compile the pinned sources. The depth pyramid is compiled
from pinned source even when V2 and culling use a packaged library.

Round screen intervals outward by half a pixel. At most four texels must
cover the whole interval, including any odd trailing row or column that
was folded into the last cell. Retain the instance if the mip chain is
insufficient or the box intersects the near plane. Invalid depth values
act as clear depth. For the furthest of the covered depths plus 0.0001,
reject only when the minimum of `z - depth * w` over the box exceeds the
roundoff allowance. This can keep extra geometry. No change to the order
of atomic insertion or to the caller's capacity obligation is implied.

## Reproduction

Build with `swift build -c release`. Run the release `aegis-benchmark`
with `--visibility-check --hi-z`. Add `--evidence-dir EXISTING_DIR`
to save 12 pairs of color and depth frames and the JSON report under a
fresh `depth-visibility` child. BGRA8 sRGB and little-endian Float32
depth are tightly packed, top row first. Set
`AEGIS_TEST_PRODUCTION_METALLIB` to the build output directory to
require the packaged path. Use `AEGIS_MEASURE_CLUSTER_LOD=1 swift test
--filter ClusterLODTests` for the separate camera LOD comparison.

The opaque lab scene has 4,096 slots and two batches. It moves a cover
both ways across 576 patches, changes projection by a pixel, tests a
cut and recovers from rejected input. Require the CPU frustum IDs on
invalidation, no lost visible ID, a separate shadow-only caster and exact
color and depth equality to the frustum-only pass at 640×360 and 641×361.
Check depth against the scene's analytical surface at every pixel.

For three 640×360 views, use six warmup pairs and 30 measured pairs per
view. Include the optional pyramid rebuild, shading and resolve. Exclude
setup, standalone shadow validation, synchronization waits and readback
from CPU through commit. Require nearest-rank p95 CPU below 5 ms and GPU
below 33.34 ms, a logical pyramid below 2 MiB, fixture resources below
128 MiB and process high water below 512 MiB. Logical and allocated bytes
overlap. Do not add them to process memory. This test does not present
frames or qualify other hardware. Retain the default unless repeated
matched measurements consistently improve GPU p95 without regressing CPU.
