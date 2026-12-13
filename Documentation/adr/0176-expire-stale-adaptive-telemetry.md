# ADR 0176: expire stale adaptive telemetry before granting work

**Status:** accepted for the experimental shared optional-work planner.

## Context

The native pressure monitor samples a fresh residency snapshot and records its monotonic observation time, but a caller can cache the returned nominal decision and CPU-work ratio indefinitely. The untimed planner then continues to grant optional physics and streaming work from values that no longer describe the machine. `ResourcePressurePolicy` already rejects duplicate or regressed timestamps for recovery accounting; a returned decision still needs an age contract when a consumer uses it later.

## Decision

Stamp every pressure decision with the monotonic time of its input sample. Add an opt-in timed planner that receives the CPU ratio's sample time, the current monotonic time, and a caller-selected maximum sample age. The age boundary is inclusive. A sample from the future or older than that bound cannot authorize new optional work. An expired CPU ratio is treated as stale for admission while its last non-future pressure level can continue bounded reductions. An expired memory decision defers admission while retaining its prior warning or critical priority and safe residency-reduction request. A future-dated memory decision is untrusted, treated as neutral pressure, and carries no reduction request.

Keep the existing untimed planner overload and streaming-decision method for source compatibility. The untimed planner is for callers that establish sample freshness themselves. The timestamp-free streaming method returns a neutral unavailable decision when called on a timed plan, because it cannot validate the plan or caller-supplied pressure at application. Timed consumers use checked grant methods at application, including an explicit physics admission cap. The native interaction replay uses the timestamped overload with injected equal sample and observation times; production owners choose and record a sampling interval appropriate to their control loop.

Freshness is not a reservation. Timed plans retain their sanitized inputs and revalidate freshness when physics or streaming consumers apply the grant, so caching a `Plan` cannot extend its authorization. Optional body creation and sector loading still pass through their owners, and `ResourceResidencyBudget.admit` remains authoritative for ledger-backed allocations. `DispatchSourceMemoryPressure` reports state changes; an old event's timestamp does not make a new monitor observation stale when that observation includes fresh measured values.

## Consequences

- Reusing a cached normal pressure decision cannot keep authorizing optional work through the timed path.
- Warning and critical decisions keep their bounded conservative response after their admission inputs expire.
- Callers must use one monotonic time domain for samples and planning, and choose their own maximum age.
- The compatibility overload remains suitable only when its caller already owns freshness checks.

## Validation

Policy tests cover inclusive age, expiry, future timestamps, stale warning reduction, and stale nominal admission. Orchestrator tests cover fresh samples, stale nominal and critical CPU, stale pressure, future CPU and pressure inputs, and revalidation of a cached plan at grant use. Physics LOD regressions verify that stale and at-cap cached plans cannot promote after the active count changes. Native monitor tests assert that each returned decision retains its observation timestamp. The interaction replay supplies explicit timestamps to both pressure and CPU samples.

## Reconsider when

An engine-owned sampler publishes a single versioned cross-subsystem sample with measured CPU, GPU, memory, storage, and thermal values. Cross-subsystem replay and independently pinned physical route captures remain required before Level 3 qualification.
