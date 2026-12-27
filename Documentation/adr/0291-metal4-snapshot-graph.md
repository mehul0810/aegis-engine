# ADR 0291: Exercise the scheduled snapshot graph on one Metal 4 queue

## Decision

[Issue #123](https://github.com/mehul0810/aegis-engine/issues/123) needs a
real scene behind the queue probe. The engine lab opts into a package-scoped
`Metal4SnapshotGraph` on macOS 26 or later. The default renderer, macOS 14
deployment target, sample pins and existing one-shot diagnostic are unchanged.
This pilot has no production qualification.

The existing snapshot planner, instance order, camera, lights, pipeline states,
vertex and fragment bindings, textures, submesh indices and base instances serve
both implementations. The pilot accepts rigid opaque BGRA8 sRGB snapshots with
one selected view and a standalone shared output. It rejects skinning, vertex
blends, LOD groups, transparent geometry, rain, conflicting output descriptors,
heap or buffer aliases and texture views. Renderer budgets still apply. Admission
caps input at 1,024 instances before culling and 1,024 draws. A single frame owns
one allocator and a 16 MiB constants buffer. Mesh and texture bytes, output, graph
heaps, driver overhead and readback storage are separate costs.

The target's compiled schedule admits `scene.opaque` then `scene.resolve`.
The first encoder clears color and depth, stores color and discards depth. The
second waits for fragment writes before a same-format blit. Both encoders use
one command on the same Metal 4 queue. Its residency set includes the shared
target heap, output, constants and referenced mesh resources. Feedback owns
the renderer, generation, bindings and output. It releases these references
before retiring the slot and waking the waiter. A result may outlive the slot.
Callers serialize encoding and keep target and output exclusive until terminal
completion. Timeout invalidates the result, stops admission and leaves the GPU's
references intact until feedback. Never read or recycle an unconfirmed image.

## Local reproduction

Use an arm64 Mac and a Metal 4 SDK. From the repository root, run

```sh
swift test -j 2 --only-use-versions-from-resolved-file --filter 'SceneSnapshotRendererTests.testMetal4SnapshotGraph|SerialMetal4ScenePassTests|NativeMetal4DiagnosticTests'
swift build -c release -j 2 --only-use-versions-from-resolved-file
.build/release/aegis-demo --metal4-diagnostic
.build/release/aegis-demo --metal4-diagnostic --scene-graph
python3 -B Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal DemoArgumentsTest.test_metal4_scheduled_snapshot_graph
```

The scene command binds the existing diagnostic to the actual Metal device.
API, device family and queue facts are separate. On refusal it runs an ordinary
graph with fresh targets when possible. A fallback retains the original
unavailable, unsupported or failed outcome and nonzero exit. No GPU means no
baseline readback. The diagnostic also injects unavailability, rejects a real
submission's otherwise successful feedback, checks ordinary recovery and
restarts on a fresh scheduler. Injected refusal does not simulate a GPU hang.

The same original floor, textured copper sphere and box from `--snapshot-lab`
run at a fixed simulation time of tick / 60 seconds. Each process warms up with
12 pairs, then runs ticks 12–191 in groups of 60 at 640×360, 320×180 and
640×360. Even ticks encode ordinary Metal first. Odd ticks reverse the order.
Each backend has independent targets, output and sentinel contents. Compare
statistics and every pixel after feedback. CPU time covers encoding through
submission. GPU time covers the complete command. Neither includes the later
CPU readback or measures display cadence.

Add `--include-pixels` to include unpadded, row-major BGRA bytes encoded as
base64 for both backends at ticks 12, 71, 72, 131, 132 and 191. Digests are
SHA-256 of those bytes before base64 encoding. After that flag,
`--inject-mismatch` deliberately changes the candidate's clear at tick 12.
Expect exit 1, the first failed pair with separate evidence, and an ordinary
recovery. The regression also holds a CPU feedback callback during resize,
then checks that a timeout cannot turn into a late success or rejection.

## Local pilot, 27 December 2026

On one 32 GiB M1 Max, macOS 27.0.1 (26A434) with Xcode 27, the
release demo ran from three fresh processes. All 540 measured frame pairs
matched byte for byte. All six checkpoints per run retained both images.
Both halves changed between the first and last shots at each size. The
SHA-256 of the 180 concatenated binary frame digests in tick order was
`ad9da9dc2ef0d6bc846361acaa79a1ed8477e566e3395475fdc50d1744f3f7d7`
on each run. The injected availability and feedback failures, ordinary
fallback and Metal 4 restart returned the original tick 12 digest.
The deliberately wrong clear produced a different digest and a failed
result. A fresh ordinary render then recovered the original image.

The table shows the **highest** per-process value for each statistic across
three runs, in milliseconds. Each process uses nearest ranks on its own
180 samples across both resolutions. The pilot required positive timings
and p99 at most 16.667 ms for each row. GPU and CPU durations overlap and
must be read separately.

| Path and interval | p50 | p95 | p99 | Max |
| --- | ---: | ---: | ---: | ---: |
| Ordinary CPU | 0.105 | 0.172 | 0.272 | 1.242 |
| Metal 4 CPU | 0.144 | 0.230 | 0.404 | 0.476 |
| Ordinary GPU | 0.195 | 0.206 | 0.471 | 0.626 |
| Metal 4 GPU | 0.195 | 0.214 | 0.536 | 0.751 |

Peak RSS was 100,843,520 bytes (limit 768 MiB) and the
slowest process took 0.75 seconds (limit 120).
Peak target reservations were 2,506,752 bytes on the ordinary path
and 2,506,752 bytes on Metal 4, each within a 16 MiB ledger.
Both drained to zero. The renderer reported 38,144 logical bytes
(limit 16 MiB). These figures describe different views of memory and cannot
be added together.

This workload presented zero frames. It leaves sustained gameplay, display
pacing, native macOS 14 runtime, a base M1 with 8 GiB and independent game
qualification open. It does not justify a default change or a speedup claim.
