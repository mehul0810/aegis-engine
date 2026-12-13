# ADR 0154: Share generic host working-set reservations

## Context

A generic snapshot session has bounded renderer inputs and target heaps. Separate
limits cannot prevent their combined estimates from exceeding a game's allowance.
[Issue #4](https://github.com/mehul0810/aegis-engine/issues/4) requires explicit
ownership and recovery. [ADR 0068](0068-shared-render-target-residency-budget.md)
tracks target heaps but does not account for renderer resources.

## Decision

An opt-in `NativeSceneSnapshotWorkingSet` combines a caller-selected renderer
budget, per-generation and aggregate target limits, and a shared
`ResourceResidencyBudget`. Existing host entry points keep their defaults.
The renderer is admitted at its planned logical resource bytes before allocating
the command queue or GPU resources. An additive renderer initializer lets other
consumers use the same ledger without the host. A denied or failed creation leaves
no lease. The renderer owns the lease, and each frame independently retains it
until abandonment or command completion. The native lifecycle also waits for
submitted frames and jobs before releasing its runtime resource.

Target generations retain their existing aggregate heap cap. An optional shared
ledger reserves the planned heap size before allocation and atomically reconciles
the reservation against device-reported heap size. A rejected resize leaves the
old target and both counters unchanged. The same target budget follows resized
sets. Its reservation remains while an exposed texture, heap, pass descriptor or
in-flight frame retains the target allocation. A consumer can share the ledger
across other owners, but must avoid counting a resource twice.

Renderer estimates cover planned mesh buffers, texture mip texels and transform
buffers. Target estimates use device-reported heap sizes. The target entries use
zero logical bytes so their allocation estimate is not reported as a logical
payload. Charges remain resident until ownership ends. These counters do not
represent physical residency, driver overhead, CPU input copies, drawable
textures, process footprint, or untracked allocations. The ledger rejects work
rather than evicting required resources. A caller can release other reservations
and retry.

## Heap observations

An owner can sample a target generation with `heapSnapshot(alignment:)`.
The alignment must be a positive power of two up to 1 GiB. The snapshot reports
Metal's heap size, used size, current allocated size and largest available
allocation at that alignment, alongside the planned and admitted heap charges.
Hold the old and new generations to observe resize overlap. Sampling does not
change reservation ownership or admission. Counters can change between reads,
so serialize external heap mutations when consistent readings are required.
Comparing largest available space across phases is a diagnostic for this heap,
not proof of fragmentation, a physical residency measurement, or a total of
process-wide allocations. A caller that creates resources directly through an
exposed Metal heap must budget those allocations separately.

## Validation

[Tests](../../Tests/Rendering/NativeSnapshotWorkingSetTests.swift) cover shared
admission, transactional resize rejection and retry, failed renderer startup,
a renderer released during a pending frame, and a native host with a pending Metal command. Device-backed tests require a
Metal device. Real game workloads and physical memory-pressure recovery remain
unverified.
