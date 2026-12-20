# ADR 0150: Budget mesh preparation and adapt optional GPU detail

## Context

[Issue #4](https://github.com/mehul0810/aegis-engine/issues/4) requires tracking
overlapping work. The [registration ledger](0147-mesh-residency-through-completion.md)
covers retained payloads. Reading a file and preparing GPU buffers also consume
temporary CPU storage. When memory is scarce, a host may be able to draw a
simpler view while an earlier frame still references the full set of meshes.

## Decision

The budgeted [pack reader](../../Sources/Assets/StaticMeshPack.swift) reserves
a caller estimate before opening a file. The lease covers the synchronous
read and decode and ends on return or error. The caller owns the returned
mesh. The [streamed route](../../Samples/NativeWindow/SectorRoute.swift)
allocates two 64 MiB estimates for its two loaders, including preflight and
boot in the same ledger. This is a sample allowance of four times the maximum
input size. It does not bound the decoder's actual working set.

For meshes without a separate sector reservation, use
`StaticMeshPack.readResident(from:budget:estimatedDecodePeakBytes:estimatedResidentBytes:)`.
The decode peak must include the output. On success the same lease moves to
CPU residency under the ledger lock. The resident estimate must cover the
logical mesh bytes and fit within the decode estimate. Failed decode or
transition drops only the candidate. Publish the new owner before releasing
the previous one. Keep the returned `ResidentMesh` alive while using its mesh,
including any asynchronous use. Copying the mesh value alone does not keep
the reservation. Callers with a separate CPU sector reservation should keep
using the decode-only overload to avoid charging the same owner twice.

The [native snapshot route](../../Samples/NativeWindow/RouteResidency.swift)
uses 4 MiB for decode and 4 KiB for each of its small resident CPU fixtures.
It checks required owner identity during optional shedding and across sector
replacement. Renderer allocations retain separate owners.

A [mesh table](../../Sources/Render/SceneMeshResourceTable.swift) can opt into
upload accounting. Each [registered upload](../../Sources/Render/StreetRenderer.swift)
reserves its logical geometry and mip allowance plus the conversion lookup
table as estimated staging bytes. A zero logical staging charge avoids counting
the resident payload twice. Initial registration, additions and replacements
use the renderer's configured budget. The returned GPU resources follow
the existing residency and retirement rules. Allocator overhead, Metal driver
storage, legacy decoration and pipeline compilation remain outside the estimate.

The [mesh session](../../Sources/Render/StreetMeshReplacementSession.swift)
accepts a caller-selected optional detail table ordered by descending priority,
a retained view and a fresh [pressure decision](0139-replayable-resource-pressure-policy.md).
The owner must supply a stable mapping of handles to optional payloads and keep
required content outside that table. A reduction evicts at most one fitting
handle, lowest priority first, skipping all placements in the retained view.
For visible degradation the host first selects a reduced view. After recovery
the session restores at most one fitting handle, highest priority first.
Only switch to the detailed view when all its handles are installed.

The [native adapter](../../Sources/Platform/NativeStreetMeshStream.swift)
reports optional rejection separately from required admission failure. Scene
validation still checks every proposed placement. This package-scoped path
does not automatically alter a game's quality profile or install an OS listener.

## Validation

- [Decode regressions](../../Tests/Security/StaticMeshPackTests.swift) check
  rejection before file access, simultaneous old and new charges, denial, retained
  ownership, malformed replacement and valid recovery. Run the release
  `aegis-demo --snapshot-route-check --offscreen` for two 32-tick sessions.
  Require two crossings and zero outstanding reservations after each drain.
  Scripted pressure and offscreen pixels cannot establish OS pressure recovery or display cadence.
- [Mesh tests](../../Tests/Rendering/SceneMeshResourceTableTests.swift) cover
  staging rejection, retry, protected handles, pending retirement and recovery.
  [Native activation](../../Tests/Rendering/NativeStreetMeshStreamTests.swift)
  checks backpressure while a required sector remains active.
- Run `aegis-benchmark --offscreen-overlap-check` to check a reduced Metal view
  and byte-identical restoration using injected pressure.
- Run `AEGIS_RESIZE_STRESS_SECONDS=180 swift test --filter testRepeatedGraphTargetResizeBudgetPressureAndRecovery`
  for [bounded resize replay](../../Tests/Rendering/SceneSnapshotRendererTests.swift).
  The test holds one submitted frame, checks that a third generation is denied,
  waits for the charged textures to release, retries and requires zero outstanding
  reservations each cycle. It fails if release fails to settle within one second.
  The replay exercises target-budget pressure on hardware. It does not induce
  system-wide memory pressure or establish sustained game performance.

## M1 Max observations

On 2026-12-12 an initial immediate-release check failed after frame completion.
The renderer had finished its own retirement but the target budget could still
include the old 49,152-byte generation. An immediate retry eventually hit the
196,608-byte cap. The test now measures the interval until the budget records
release and keeps the same cap and retry requirements.

A 180-second debug replay completed 200,100 cycles at 64×64 and 96×96.
It observed 4,638 delayed releases with a maximum sampled wait of 0.278 ms
rounded up, including polling overhead. The reservation peak was 196,608 bytes
and the end count was zero on every cycle. Sampled Metal allocation started at
9,830,400 bytes, peaked at 10,371,072 and ended at 10,174,464. Process footprint
started at 9,011,992 bytes, peaked at 19,563,312 and ended at 18,613,040.
The renderer was still alive at the final sample. These counters overlap and
neither returned to its starting value. No driver-wide recovery is inferred.
