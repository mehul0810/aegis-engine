# ADR 0109: Add a bounded CPU scene-visibility reference index

## Status

Accepted as an experimental CPU helper and synthetic comparison. Renderer integration,
world-stream scaling, and GPU visibility remain open.

## Context

ADR 0074 keeps generic scene frustum culling opt-in and uses a per-instance CPU sphere scan.
That scan is the correctness reference for a possible hierarchy. Issues #2 and #4 are still
open, so this change must stand on its own and cannot assume new graph execution or residency
contracts. A GPU path has no measured comparison against this reference yet.

## Decision

Add an internal, immutable BVH over one caller-supplied active set of view-relative bounding
spheres. The set is capped at 65,536 items. Internal AABBs are only a conservative broad phase;
leaf spheres use the same six-plane `SceneSnapshotCameraFrustum` test and float-roundoff
tolerance as the scan. Queries return source indices in ascending order. Invalid bounds fail
open as visible. Invalid identities or an over-budget set make index creation fail so a caller
can keep using the scan. Camera and shadow views query the same data independently; the helper
does not infer occlusion or combine their result sets.

Add an internal LOD policy version 1 that accepts caller-supplied projected-error estimates; it
is not wired into the current planner. `maximumProjectedErrorPixels` remains a hard ceiling,
consistent with ADR 0073. Without a valid matching prior state, the policy chooses the coarsest
level at or below that ceiling. With matching state, entering a coarser level requires its
estimated error to be at or below the ceiling multiplied by `1 - hysteresisFraction` (10% by
default); an already selected coarse level is retained only while its error stays at or below
the ceiling. The entry margin provides transition hysteresis without exceeding the caller's
quality budget. The helper does not change the current renderer's stateless selection until a
future integration carries selection state with a stable per-instance or per-group identity.

The hierarchy is not wired into frame planning and does not change public defaults. No GPU
traversal or indirect draw path is added: the available measurements cover only the synthetic
CPU reference on one local Apple Silicon host, and cannot support a cross-tier GPU decision.

## Consequences and limits

The release test compares the same synthetic view and all-active input set at increasing scene
counts. It holds the visible count at 128 while off-screen entries grow. The index has a build
cost, so it is useful only when reused across enough queries; this test does not establish how
often a real game's active set changes. It also does not model a fixed streamed active window
while total world extent grows. That comparison requires the game-defined streaming integration
and remains an issue #9 gate.

Reported `estimatedStorageBytes` counts retained Swift array element storage only. It excludes
allocator overhead, temporary build storage, and actual CPU/GPU residency. The synthetic seam
and occluder checks prove equality with the current sphere scan for the exercised bounds, not
production mesh visibility, depth occlusion, temporal stability, or GPU submission correctness.

## Validation and revisit

The original isolated checkout at `4200b10` passed `swift test -j 2` and
`swift build -c release -j 2`. After replaying the change on current `main` at `2cdcd8c`,
`swift test -c release -j 2 --filter SceneSnapshotVisibilityIndexTests` passed all four focused
tests and reported:

| Total items | Visible | Build | Scan p95 | Index p95 | Node tests | Sphere tests | Estimated retained bytes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 512 | 128 | 575.583 µs | 5.417 µs | 4.500 µs | 35 | 128 | 73,632 |
| 4,096 | 128 | 477.417 µs | 31.125 µs | 4.667 µs | 41 | 128 | 589,728 |
| 16,384 | 128 | 2.071 ms | 116.417 µs | 5.125 µs | 45 | 128 | 2,359,200 |

These are local synthetic CPU timings, not tier targets. At 512 items the query difference is
within timing noise, so the measured benefit does not support paying the build cost. At 4,096
and 16,384 items the query savings would repay the measured one-time build after about 19
identical queries at either size, if the active set and view-relative bounds could be reused.
The refreshed revision's full suite and release build are left to the existing
GitHub workflow. Revisit after fixed-active-set versus world-size measurement in a consuming
stream, stable LOD transition captures, and repeated p95 CPU/GPU, draw-count, and memory
measurements on both hardware tiers. Do not enable a GPU path without that matched workload
evidence.

## Repeated façade experiment (#9 and #165)

Run on a Metal host from the repository root.

```sh
AEGIS_MEASURE_CLUSTER_LOD=1 swift test -j 2 --filter 'ClusterLODTests|SceneSnapshotVisibilityIndexTests'
```

Compare one four-metre façade against sixteen one-metre instances of
one repeated panel. Both use the existing generic renderer and scheduled
opaque pass. The full mesh has 3,200 triangles and 35 mm relief. The
coarse level drops the relief while preserving every metre boundary.
The V1 selection uses a 0.5 pixel budget and one view's hysteresis.
The game owns the authored partition and the moving opaque screen. Only
for this camera-aligned fixture, reject a patch when its full projected
bounds lie strictly within the screen at both depth extremes. This is
an experimental CPU submission filter. It cannot be used for translucent,
rotated or perforated occluders or to remove shadow casters.

At 4, 8 and 16 metres, include a local origin change and reveal.
Require exact equality with unpruned submission and stale-index fallback.
Compare each alternative to full detail at 128², requiring identical
red façade silhouettes and mean absolute BGRA channel error at most
2/255. Reject a one-byte renderer budget and recover with at most 2 MiB
of logical resources per renderer plus a shared 1 MiB target budget.
Record CPU submission and GPU command p95 below 33.34 ms each over
20 draws per case. Count serial wall hitches separately. Setup includes
mesh construction. Rebuilding the visible set includes snapshot and
index construction. The two timings are separate from warmed draws.

A separate admission loop replaces a complete sector renderer four times
at four metres. Count wall times above 33.34 ms from mesh generation
through the first readback. Require unchanged pixels after refusing a
one-byte budget and after each successful replacement. Limit the old
and new logical resource pair to 4 MiB. The warmed comparison keeps its
reference renderers alive separately. No disk paging is involved. Logical bytes omit driver overhead.
A repeated panel favors instancing and does not model arbitrary unique
geometry. Keep ordinary mesh LOD as the fallback. No page cache, GPU
traversal, indirect draw or multi-tier qualification follows from this
comparison. A separate pinned workload must measure real streaming
hitches before considering a production residency policy.

At 16 metres, both paths must preserve the entire image when the
origin moves eight metres. Surface grain in the simple snapshot shader
previously depended on the rebased translation. It now uses scaled
mesh-local XZ. Instances can repeat a pattern and a different partition
can change it. Use authored textures for cross-mesh continuity. Street
props retain the previous world-coordinate pattern.

## Disk window comparison for #165 and #9

Frozen workload for the same opt-in command above. Author 2, 4, then 8
distinct four-metre relief sectors in a disposable directory. For every
sector write both whole and 16-patch fine binary static packs. Both
layouts retain the same procedural coarse levels. Keep only one sector
active and one incoming. Read sectors 0 → 1 → 0 at every size using the
same camera and 128² target. Reject a truncated incoming page, preserve
the old pixels, repair, and recover the original image on return.
Limit each layout to 2 MiB of packed inputs per sector, 2 MiB logical
renderer resources per sector, 4 MiB during replacement, 1 MiB for the
camera index and the previous target budget. Count admission hitches
above 33.34 ms through first synchronous readback. A hitch blocks
recommending adoption, not collection of the comparison.

At 4 and 16 metres compare CPU scan and index on the same snapshot
with 32 extra offscreen instances per layout. Require exact image,
draw and triangle parity, nonempty visible façade, and the previous
silhouette and 2/255 mean channel error gates against whole full detail.
Use 20 warmed draws per mode and require CPU submission and GPU command
p95 each below 33.34 ms. Track rebuild and wall hitches separately.

`testStaticPackWindowAndCameraIndex` uses `StaticMeshPack.encodeBinary`
and `read(from:)` for the relief. The whole and partitioned versions
sample the same deterministic lattice. Height varies by sector and
tile, and the sector tint makes stale output detectable. The fixed
central screen admits eight of sixteen pages. The last requested
page is truncated on the outbound transition, after the first seven
reads. Successful replacement waits for the first rendered image
before releasing the old renderer. The test checks that its weak
reference clears. This measures logical ownership, not when Metal
or the OS frees memory. Coarse meshes and screen are synthesized
during admission. Targets, readback and reference images are
separate from the renderer pair.

The on-disk extent grows while the route, active instances and file
names requested stay fixed. The test includes decoding, renderer
construction, submission and readback in admission, excludes fixture
authoring and corruption injection, and does not flush the OS file
cache. It measures a synchronous, game-owned policy on generated
geometry. It cannot establish cold I/O, arbitrary occlusion, independent
consumer performance, GPU traversal benefit or another hardware tier.
Use existing whole-mesh LOD and scan fallback outside the experiment.
