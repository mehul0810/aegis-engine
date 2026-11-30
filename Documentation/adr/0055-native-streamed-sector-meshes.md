# 0055 — Admit and evict sector meshes in an opt-in native scene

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
