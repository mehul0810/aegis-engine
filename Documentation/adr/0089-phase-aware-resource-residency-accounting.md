# ADR 0089: phase-aware resource residency accounting

**Status:** accepted for an experimental Core accounting foundation.

## Context

The engine has selected logical asset limits and a shared counter for generic scene target heaps. Those counters do not represent temporary decode peaks, staging buffers, active resident resources, or allocations retained for in-flight users. Process physical footprint and Metal device allocation are sampled separately in some presentation and benchmark paths, but neither reading can be attributed to one resource and they may overlap on unified memory.

Resource counters are needed before consumer-specific pressure policy can safely evict, degrade, or reject work. This first slice is limited to accounting primitives and synthetic tests; it does not change render graph scheduling, asset loading, or the native host.

## Decision

Add a thread-safe `ResourceResidencyBudget` in Core with caller-supplied limits for decode peaks, staging, resident resources, in-flight retirement, aggregate estimated bytes, and aggregate logical bytes. There is no engine-wide default budget because consumers choose limits for their workload and hardware.

Each `ResourceResidencyEstimate` keeps logical payload bytes separate from estimated allocation bytes. An admitted lease occupies exactly one phase. A transition replaces its prior estimate atomically; failed transitions preserve the old charge and check the destination phase's existing usage. Resource replacement uses a new resident lease while the old lease moves to in-flight retirement, so both remain charged until the old allocation and users are gone. Cancellation marks decode and staging leases obsolete but retains their charge until work and associated allocations have ended and the owner releases the lease. A late completion holding a canceled lease cannot transition it back into the budget. Lease teardown releases any remaining charge.

Limits include a caller-selected live-lease count bounded by a hard supported maximum. This prevents many tiny or zero-estimated-byte entries from growing ledger bookkeeping beyond its configured entry budget.

OS process-footprint and Metal device-allocation measurements use a separate typed input and are reported independently from logical bytes and estimated charges. The Core model does not call Metal or OS measurement APIs, assign aggregate readings to individual resources, or add the counters together.

## Alternatives

- **Keep relying on logical asset sizes and target-heap bytes:** rejected because those values omit distinct temporary, staged, resident, and retiring allocations.
- **Create a hidden process-wide budget:** rejected because game consumers need explicit ownership and hardware-specific limits.
- **Trigger eviction directly from the accounting ledger:** deferred because the ledger cannot know resource priority, active references, or safe consumer-specific degradation choices.
- **Wire every loader, renderer, and native host in this change:** deferred to follow-up integrations so ownership and recovery can be tested at each actual consumer.

## Consequences

- Synthetic callers can enforce separate phase limits and an aggregate estimate ceiling before proceeding with work.
- Live ledger records have a separately configured count ceiling in addition to byte limits.
- Stale completion attempts after decode or staging cancellation are rejected without changing current usage.
- Canceled work remains charged until explicit release or lease teardown after completion; cancellation alone never frees capacity.
- Logical and estimated counters have current and peak values; process and Metal measurements have separate latest and peak values.
- Limits and estimates remain claims made by callers. The ledger does not measure allocations, guarantee a driver-wide memory cap, or provide pressure-driven eviction, priorities, or hysteresis.
- Existing scene mesh, asset catalog, target heap, streamed resource, and native presentation paths are not yet charged through this ledger. Hardware high-water, resize oscillation, pressure recovery, and workload integration remain required before broader residency claims.

## Validation

Pure Core tests cover per-phase and aggregate rejection, transactional destination-phase checks, integer overflow, cancellation and stale completion, overlapping retirement and replacement, live-record bounds, measured-counter separation, and lease teardown. `swift test -j 2 --filter ResourceResidencyBudgetTests` passed 11 tests; the full `swift test -j 2` run passed 200 tests; `swift build -c release -j 2` completed; and `python3 Scripts/test-capabilities.py` passed 11 checks. These are synthetic accounting and repository checks; no physical-device pressure, resize-recovery, or native-host integration run was performed.

## Reconsider when

Integrate the ledger with one concrete runtime owner and prove admission, cancellation, resize, teardown, and in-flight retirement accounting against that owner's resource lifetime. Then compare the ledger's estimated high-water with independently sampled process footprint and Metal allocation during physical-device boundary oscillation and memory-pressure recovery.

## Follow-up

[ADR 0146](0146-shared-sector-reservations.md) connects the ledger to staging and resident payloads in asynchronous sector streams.
[ADR 0147](0147-mesh-residency-through-completion.md) tracks registered meshes across replacement and Metal completion.
[ADR 0150](0150-mesh-pressure-and-transient-charges.md) covers decode and upload estimates, optional GPU detail and resize recovery.
