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

Add an internal LOD policy version 1 that consumes the existing planner's projected-error
estimates. `maximumProjectedErrorPixels` remains a hard ceiling, consistent with ADR 0073.
The coarsest level may be entered only when its estimated error is at most 90% of the ceiling;
an already selected coarse level is retained only while its error stays at or below the ceiling.
The 10% entry margin provides transition hysteresis without exceeding the caller's quality
budget. The helper does not change the current renderer's stateless selection until a future
integration carries selection state with a stable per-instance or per-group identity.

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

| Total items | Visible | Build | Scan p95 | Index p95 | Sphere tests | Estimated retained bytes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 512 | 128 | 183 µs | 5.33 µs | 4.42 µs | 128 | 73,632 |
| 4,096 | 128 | 514 µs | 29.29 µs | 4.54 µs | 128 | 589,728 |
| 16,384 | 128 | 1.85 ms | 115.25 µs | 4.71 µs | 128 | 2,359,200 |

These are local synthetic CPU timings, not tier targets. The 512-item query difference is within
timing noise and build amortization is material. At 4,096 and 16,384 items the query savings
would repay the measured one-time build after about 21 identical queries at 4,096 entries and
17 at 16,384 entries, if the active set and view-relative bounds could be reused. At 512 entries
the small query-time difference is within measurement noise, and build amortization is not
persuasive. The refreshed revision's full suite and release build are left to the existing
GitHub workflow. Revisit after fixed-active-set versus world-size measurement in a consuming
stream, stable LOD transition captures, and repeated p95 CPU/GPU, draw-count, and memory
measurements on both hardware tiers. Do not enable a GPU path without that matched workload
evidence.
