# ADR 0055: Admit and evict sector meshes in an opt-in native scene

## Decision

Use the existing registered-mesh budget and retirement code on the native
renderer and its Metal queue. A streamed scene can request one upload or
eviction per draw tick. The controller checks the current accepted view
before eviction and validates a new snapshot against installed handles.
An inadmissible mutation or snapshot leaves the last valid view drawable.

Commit a retaining command only after recording its submission with the
lifetime owner. This experimental path admits one active and one retiring
command. Keep the normal native path's existing submission policy.

The sample bundles three original synthetic V3 static mesh packs. The boot
tile is decoded before AppKit starts. Sector requests use the bounded pack
decoder from a worker task and validate the decoded mesh against its declared
512-byte logical reservation. Two load slots and a three-sector window bound
the work. A sector must have a decoded payload and an installed handle before
movement can use it. Upload remains synchronous on the owner's executor.
Decoder scratch and GPU bytes are separate from sector accounting.

### Sector activation

For a streamed sector, prepare the [complete generation](0093-versioned-sector-generations.md)
and local frame before proposing a view. The session checks the mesh mutation result, the
active placement and every referenced handle before committing the view and the consumer's
collision and navigation state in one main-actor turn. A replacement requires a distinct
installed handle during overlap. A pending proposal or failed admission leaves the previous
view and queries active. The command holds that frame's sector owner through completion.
Existing streaming closures without a sector transaction keep their original behavior.

## Verification

Run the native sample with `aegis-demo --streamed-sector-route`.
`--streamed-sector-route-check` drives the same scene and mutation controller
with scripted input. The Metal readbacks check objective completion, starting
mesh eviction, repopulation from the bundle and byte-identical reset. The
check also rejects a valid boot pack under an insufficient reservation. A separate test holds a command on
a Metal event and verifies mutation admission, snapshot rejection and the
old and new pixels. A background smoke on M1 Max presented three drawables.

The sample uses declared logical charges. Visible traversal, representative
upload latency, physical memory, production file streaming and multiple
active frames need additional evidence.

## Repeated residency report

`aegis-demo --streamed-sector-route-report` emits schema 2 JSON. It runs
eight cycles on one renderer, crosses 0 → 1 → 2 → 1, and resets to sector 0
each time. Every cycle visits the three-mesh window in both directions,
evicts the starting mesh before capturing the goal, and checks that reset
restores the starting mesh set and exact pixels. The scripted check runs
one cycle and retains its goal and reset checkpoint format.

A release run on the M1 Max measured 17 uploads and 16 evictions. Peak
logical mesh residency was 840 bytes against the 2,048-byte budget and
returned to 560 bytes at every reset. The 128 × 128 offscreen captures all
reported 966,656 device-allocated bytes after startup. Process footprint
was 14,222,032 bytes at the first start and ranged from 14,320,336 to
14,566,096 bytes across resets. CPU update p95 was 0.0019 ms without a
mutation, 0.0633 ms with upload, and 0.0179 ms with eviction. Load
settlement wall time p95 was 0.4241 ms over 33 samples, including scheduled
drain steps that can do no work.

Update categories exclude telemetry and readback. The allocation and
footprint snapshots are taken after completed commands and cannot show
the intervening physical high-water mark. A separate offscreen control
still holds a GPU command during eviction to test the retirement charge.
These small bundled packs and serial captures establish repeatability for
the fixture. Representative asset sizes, overlapping native frames,
visible hitches, thermal behavior, and sustained display cadence remain
unmeasured by this report.

## Compiled mapped asset control

Use the existing original storefront fixture to compare the same scripted
route with heavier geometry and mapped materials. Generate it and compile it
offline before passing it to the report.

    python3 Scripts/generate-storefront-fixture.py /tmp/aegis-stream-storefront.gltf
    swift run -c release aegis-benchmark --compile-static-gltf /tmp/aegis-stream-storefront.gltf /tmp/aegis-stream-storefront.mesh --binary
    swift run -c release aegis-demo --streamed-sector-route-report --goal-pack /tmp/aegis-stream-storefront.mesh

The optional pack replaces the last sector's rendered mesh and uses the
sample's fixed storefront placement. Route collision and the objective keep
the existing sample rules. The sample preflights the pack with the same
bounded decoder before requesting a device, so measured loads can have warm
file data. The async loader decodes it again on each admission. The sample
reserves 320 KiB per sector for this run and the renderer allows a fourth
reservation for retirement. The packed byte count does not determine its
decoded and GPU logical charge. The regular report keeps its original budget.

On the M1 Max, the 143,458-byte binary pack changed 3,482 of 16,384 pixels
at each goal against the same pose with just that placement omitted. The
eight cycles peaked at 278,832 logical mesh bytes and reset to 560 bytes
with exact pixel parity. Device allocation was 1,163,264 bytes at the
goal and 966,656 bytes at every reset. Process physical footprint peaked
at 15,303,352 bytes at the capture checkpoints. CPU update p95 for the
mixed set of 17 uploads was 1.102 ms, and p95 for 16 evictions was
0.031 ms. The measured commands are serial and offscreen. Measure
representative in-flight allocations and actual displayed traversal
before using these numbers as production budgets.

### Pending retirement control

The `--goal-pack` mode now holds an additional command with a Metal shared
event at each reset. The held command renders the already-verified goal pose
and uses its own color, depth and readback targets. The route evicts the
storefront on the CPU and submits the reset frame on the same queue before
releasing the event. A `pendingRetirement` sample records residency with
both commands committed. The held goal and new reset pixels must match the
corresponding serial references byte for byte.

Across eight cycles on M1 Max, logical residency remained at 278,832 bytes
with two installed handles while the evicted mesh was held, and fell to 560
bytes after completion. The Metal device counter was 1,392,640 bytes while
pending and 1,196,032 after each reset. Those totals include the second set
of readback targets. The sampled process footprint peaked at 21,283,536
bytes and includes other process allocations. The event deliberately delays
GPU progress and does not model frame-time overlap in an interactive
renderer. The report does not treat that delay as an upload or draw timing.
