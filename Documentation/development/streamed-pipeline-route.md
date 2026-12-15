# Registered material startup and sector replacement

## Workload for #177 and #95

Use an idle Apple Silicon Mac and record the exact revision,
`sw_vers`, `swift --version` and the Metal device. Start the route in
a fresh test process, then run the failure controls separately.

```sh
AEGIS_MEASURE_GENERATIONS=1 swift test -j 2 --filter StreamedPipelineTests
swift test -j 2 --filter 'SceneMeshResourceTableTests|SceneMeshTextureSharingTests'
```

The first route starts immediately after renderer setup, with no warmup
draw. A 60 Hz StreetSimulation walk drives a camera over 32 submitted
frames. The camera sees two placements of each of two registered meshes
at 128 × 128 SDR. Both sectors start with the same red material. Switch
one sector to blue on tick 16, restore red after the lap, reset the
simulation and repeat. Compare the entire readback at each tick. The
first and last images must differ. The route uses the real offscreen
encoder with a synthetic view. A fresh process can have a warm driver
cache. No presented frame, native gameplay hitch or general GPU compiler
behavior follows from these timings.

## Admission and ownership

The caller builds a bounded SceneMeshResourceTable. The table handle
identifies a registered slot, never a durable version of its payload.
The renderer owns the device, attachment format and the pipeline cache.
With material sharing enabled, setup eagerly creates the one registered
textured variant needed by both sectors. Live counters include replacement
upload requests. The public setup counts stay fixed. A rejected upload
can still have requested a pipeline. At most 32 keys are retained. The
fallback creates uncached pipelines and does not change existing entries.
See [ADR 0054](../adr/0054-renderer-local-mesh-pipelines.md) for attachment
rejection and explicit direct creation.

Retain the old command behind a shared event. Admit a replacement, submit
the new generation to its own targets, reject early eviction and release
the fence. Both commands must complete. Require exact prior pixels on
the old targets and the same changed pixels under selective and whole
table replacement. Evict the replaced sector, reject its stale draw,
compare the remaining neighbor against its original isolated image,
then evict it and require zero registered charge. The session serializes
mutations and owns mesh accounting. The caller owns target isolation,
command completion and retiring the view. Reuse with the same handle
requires a fresh upload. Tracked rigid actor history only matches
unchanged version markers, as checked by SceneMeshResourceTableTests.

## Frozen limits

- Renderer setup below 2 seconds, Metal allocation delta below 128 MiB.
  Bound each offscreen target plan by 1 MiB. The device delta is an
  observation across setup and does not measure peak physical memory.
- Two setup requests, one pipeline creation, one shared texture upload.
  Every swap requests the same variant. No additional registered
  pipeline creation during either lap.
- No lap frame above 33.34 ms. CPU submission and command GPU p95 each
  below 33.34 ms. Wall time includes simulation, replacement where
  applicable, encode, readback and completion wait. It excludes copying
  completed pixels for comparison. Report CPU p95 and p99, first frame
  and maximum wall time. Measure replacement separately during the
  held submission. Require selective upload below 33.34 ms. Report the
  whole renderer rebuild as a baseline.
- Holding an old generation must cost exactly three logical mesh charges
  for selective replacement and four for whole-table replacement.
  Logical charges deliberately ignore texture sharing.

## Replacement failure and batching controls for #95

Hold the old submission behind an event. Inject a nil index buffer
after vertex allocation, then cancel a separate replacement at its last
checkpoint after upload and before retirement. Each rejection must leave
both handles, two resident charges, no retirement charge, no staging
bytes and the full prior image intact. Require zero leases after eviction.
The injected allocator result tests rollback without exhausting the GPU.
Cancellation observed after the checkpoint belongs to the next operation.

For selective and whole-table replacement, require three color draws
(one static and two indexed batches with four mesh instances), three
pipeline binds and one pipeline identity change after the initial bind.
A neighbor-only frame drops to two draws and two binds, with one switch.
Count encoded calls, not hardware counters. Compare 32 additional fixed
views after each successful replacement. Require identical readback on
every frame and CPU submission p95 and p99 below 33.34 ms, using nearest
rank. CPU time covers command creation, batching, encoding, readback
scheduling and commit. It excludes the GPU wait and pixel comparison.

The route does not supply an independently pinned game, actual device
exhaustion or physical 4K qualification. Keep those limits explicit.

A handle selects a slot. For manual preview, the package also captures
the current table's identity markers before invoking the staging callback.
These markers retain no GPU buffers. The caller checks them before diffing
and again before uploading. A successful selective or whole replacement
invalidates the prior revision even with identical slot IDs. A failed
allocation or cancellation leaves the old revision valid. Passing an
old revision must fail before any new pipeline request. The preview
baseline assumes fixed membership, so the internal host rejects simultaneous
streaming and manual preview. The public constructors already separate them.

Both replacement policies must turn visible red pixels blue on the left
and preserve the entire right half of the same frame byte for byte.
