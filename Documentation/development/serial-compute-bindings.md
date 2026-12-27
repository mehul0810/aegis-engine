# Bounded serial compute binding admission (#155)

`SerialComputeGrid` is an optional public AegisMetal contract. It does not introduce another command
queue, scheduler, allocator, residency ledger, runtime dependency or Metal 4
requirement. HDRLightingLookupPass, SkinDeformationPass and the
BoxVolumePass/ReliefProfile surface-grid kernel use the same validated
dispatch path; their tighter allocation, slot and typed shader contracts
remain the owners of their data.

A caller supplies a trusted Metal compute pipeline on the original queue's
device. The grid retains only the queue and dimensions (up to 4,096 x 2,048,
depth one, 1,048,576 threads total). The retaining command must still be
unsubmitted. Admission checks group dimensions and product against device
and pipeline limits. A request can describe at most sixteen buffer,
texture and inline bindings in total, and 4,096 aggregate inline bytes.
Buffer and inline-constant indices share their argument table; texture
indices are separate. Buffer offsets are 16-byte aligned and the asserted
minimum ranges must fit within the buffer. Root 2D textures must have the
expected format/extent, one level/sample and shader read/write usage
matching the declaration. Repeated bindings to a writable resource, texture views,
buffer-backed/IOSurface textures, untracked resources and heap resources
are rejected on this conservative baseline. Duplicate read-only references
are accepted without counting their size twice.

The admission receipt reports threads, distinct resource count, and the
sum of bound resource allocation lengths (or full buffer length if larger)
plus inline constants. The caller selects a bound up to 512 MiB; this
amount is not an allocation, residency reservation, driver scratch
measurement or a competing pressure ledger. Existing residency budgets
remain the resource owners. The shader is trusted: the binding declarations
must accurately describe its access, type, buffer footprints, and limits.
The contract does not provide GPU-side range enforcement, reflection,
protection against unsafe shader code, or detection of aliased external
memory wrapped by separate buffer objects. The consumer must also ensure
that imported resources remain live, distinct, and free of conflicting
accesses from other queues/CPU writes.

Validation precedes encoder creation. A failed request leaves the caller's
command unsubmitted and does not acquire a slot or issue a partial
dispatch. Skin buffers remain slot-owned: preparation writes only the
validated palette after encoder creation, and a successful encode continues
to require completion/error before reusing a slot. Discard an unsubmitted
command if abandoning it. Never submit a discarded command. Submitted
work must drain. The baseline uses sequential encoders, hazard-tracked resources
and committed order on the caller's serial queue. The caller still owns
synchronization and must close any prior encoder before use.

## Consuming a specific lookup update

Use [HDRLightingLookupPass](../../Sources/Render/HDRLightingLookupPass.swift)
from one encoding owner. The original `encode` returns a reusable raw
texture. Callers still manage every read and any aliases themselves.
For a single dependent compute dispatch, use `encodeUpdate` and pass
its result to `encodeRead(after:command:pipeline:group:buffers:constants:)`.
The reader gets the tracked RGBA16Float texture at index 0. It must use
the update grid dimensions. Its buffers and inline constants are subject
to the same admission checks as any other grid. In both modes the caller
owns the shader and must prevent external writes through existing aliases.

An update identifies one pass, one live retaining command and one
successful encode. It is consumed by the first accepted read. A newer
successful write in either mode supersedes it, even on the same command.
Rejected parameters and bindings preserve the outstanding dependency.
A failed read emits no reader and does not undo an earlier writer. If the
reader is required, discard the entire unsubmitted command on failure.
An update does not keep the command alive. Never submit an abandoned
command. Stop issuing work when tearing down, then wait for submitted
commands to complete or fail before releasing their slots. No implicit
cross-queue ordering, historical texture storage or shader reflection is
provided.

## Reproduce the local workload

```sh
AEGIS_MEASURE_COMPUTE=1 AEGIS_TEST_RELIEF_VOLUME=1 swift test -j 2 --filter 'HDRLightingLookupPassTests|SkinDeformationPassTests|ReliefVolumeTests|SerialComputeGridTests'
swift build -c release -j 2
.build/release/aegis-benchmark --serial-compute-report
```

Keep the [24-command deformation and lighting control](room-route.md)
and its 33.34 ms GPU p95 limit. The additional [report](../../Benchmarks/GPU/SerialComputeReport.swift)
performs a changing HDR lookup update, a dependent wall and pane ray
generation pass and the existing [box volume composite](../../Sources/Render/BoxVolumePass.swift)
in one retaining command. Compare submission depths one and two on
the same queue. Each depth uses a single map, one exclusive buffer pair
per pending command, eight warmups and 120 timed 128 × 64 images.
Only the host queue depth changes. CPU reference evaluation, hashing
and resource construction remain outside submission timing.

At each depth the report requires 120 distinct image hashes. The
two series must match. A separate [Double reference](../../Benchmarks/GPU/LookupVolumeReference.swift)
checks every pixel for an absolute channel error of at most 0.0001.
Submission p95 must be under 5 ms, GPU p95 under 33.34 ms and observed
start-to-host-completion p99 under 100 ms. The JSON contains the raw
times, including both completion observations before any pixel analysis,
and the per-frame errors and digests. Require peak process RSS under
512 MiB and record sampled Metal allocation separately.

The ledger charges a conservative 256 KiB for the lookup and 768 KiB
per buffer pair before allocation. Peak logical bytes at depth two are
1,114,112. Require zero remaining leases after drain. A separate shared
event holds two submitted commands to check that a third reservation
is denied. Release the event, verify both outputs and reuse a slot.
This control, a discarded command and the fog-disabled fallback run
outside timed groups. A shared event here is a test fixture, never a
requirement on the lookup API. Ordinary tests exercise invalid bindings,
stale reads and retry without the device timing requirement.

This is an offscreen engine fixture. Keep #155 open for a separately
pinned application and its workload-specific hardware budgets. Existing
lookup qualification does not extend to this handoff or the new workload.
