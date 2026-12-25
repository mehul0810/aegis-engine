# Bounded serial compute binding admission (#155)

SerialComputeGrid now exposes the existing serial grid admission as an
optional public AegisMetal contract. It does not introduce another command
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
matching the declaration. Distinct writable aliases, texture views,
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
command if abandoning it; never later submit a discarded command. Submitted
work must drain. The scoped baseline uses sequential encoders, hazard-tracked resources
and committed order on the caller's serial queue. The caller still owns
synchronization and must close any prior encoder before use. The added
numerical dependency regression is not evidence of successful execution
until run. No cross-encoder guarantee beyond the caller's qualified
Metal ordering or implicit multi-queue synchronization is introduced.

Added regression source covers malformed indices/ranges, queue/status,
unretained commands, threadgroup limits, usage/format/extent mismatches,
tracking and alias rejection, footprint bounds, and a fill/increment
dependency through two ordered encoders. Existing lookup/deformation and
relief/volume regression sources exercise the migrated paths. Tests/builds
were not executed for this implementation draft. The previous serial vs
queued benchmark in room-route.md is evidence of its pinned old revision,
not this change. Re-run the exact existing workload plus independent
consumer, compare equal readbacks, and measure CPU submission, GPU tails,
footprint/residency, pressure, teardown and failure. Freeze budgets before
physical qualification. Issue #155 remains open; no maturity promotion.
