# ADR 0231 — Contiguous physics scratch

## Decision

For #13, keep the [existing admission policy](0170-physics-gameplay-and-reserves.md)
and use one contiguous LIFO stack. Previously, after a 12 MiB block, an 8 MiB
block moved entirely to the second stack. A subsequent 10 MiB block could
terminate the process even with 32 MiB funded and only 30 MiB requested.

Reserve 32 MiB of anonymous virtual address space per world on macOS. Enable
read/write access to the first 16 MiB during construction and the other half
only after acquiring a second slot. Eight single-slot worlds reserve up to
256 MiB of address space. Writable scratch stays at or below 128 MiB across
all worlds and clones. Neither number measures physical residency.
Mapping or protection failure returns through existing capacity errors and
releases the attempted charge. The worker path only advances a bounded cursor.

`peakScratchBytes` counts aligned live bytes. `peakOverflowBytes` still counts
whole blocks from the first crossing of the primary watermark through nested
allocations while funded. It can exceed 16 MiB. Use the total peak to restore
the working grant after a completed tick. Do not replay that tick.

## Verification and limits

Run `bash Scripts/test-jolt-admission.sh .build/release` after a release build.
Check injected mapping and protection failures at admission, successful retry,
eight-slot denial and recovery, 12 + 8 + 10 + 2 MiB, seam writes, refusal
of one extra byte without mutation, reverse unwind, a single 32 MiB block,
solver reuse and slot release. The isolated test calls the allocator's
nonfatal probe for oversized requests. Jolt itself cannot accept a failed
nonzero allocation. True in-flight exhaustion and invalid frees remain fatal.

`aegis-demo --snapshot-interaction-check` uses a funded one-byte watermark
to verify spill accounting, refusal and recovery against the reference route.
It does not simulate physical memory pressure or demonstrate survival of
heap exhaustion, a native crash or a workload above the funded bound.
