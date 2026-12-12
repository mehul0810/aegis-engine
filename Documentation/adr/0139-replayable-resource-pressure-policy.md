# ADR 0139: replayable resource pressure decisions

**Status:** accepted for an experimental Core policy seam.

## Context

Core has a phase-aware `ResourceResidencyBudget` for caller-estimated resource use and separately sampled process-footprint and Metal-allocation values. It has no decision policy for optional work under pressure. `QualityProfileAdvisor` recommends only game-authored profiles that pass measured quality, display, thermal, and resource checks; it does not apply them.

## Decision

Add a platform-neutral, stateful `ResourcePressurePolicy` that consumes an injected budget snapshot and optional system-pressure sample. Callers configure byte thresholds per source, optional work and residency-request ceilings, a recovery low-water mark per byte source, a stable-sample count, and a cooldown. There is no default hardware tier or implicit engine-wide budget.

Keep engine-estimated bytes, process physical footprint, Metal allocation, and system pressure as distinct inputs. Never add estimated or aggregate measurements together. A warning or critical input escalates immediately. Missing configured telemetry blocks optional admissions and cannot advance recovery. Recovery requires all configured sources to be complete and at their low-water marks for the configured sample count and cooldown.

In normal conditions, the policy may recommend an optional admission ceiling bounded by both the caller's per-admission maximum and the remaining configured `ResourceResidencyBudgetLimits` total. Under observed pressure, it may request a bounded reduction from the current resident estimate. The request applies only to subsystem-selected noncritical resources; it neither frees bytes nor grants authority to evict. Actual allocations remain subject to the existing budget's `admit` operation. Mandatory resources, simulation state, and manual/fixed quality settings are outside this policy. Callers continue to use `QualityProfileAdvisor` for prequalified quality-profile choices.

The policy is opt-in and has no native telemetry integration or runtime consumer. It does not change default behavior, add accounting, apply quality settings, or make production memory claims.

## Alternatives

- **Fold pressure thresholds into `ResourceResidencyBudget`:** rejected because the ledger owns accounting, not system policy, telemetry freshness, or subsystem eviction safety.
- **Sum process, Metal, and engine-estimated counters:** rejected because the readings describe different scopes and may overlap on unified memory.
- **Use installed memory or chip tiers as default thresholds:** rejected because they do not describe available capacity for a given game or workload.
- **Evict resources or change profiles inside Core:** rejected because only resource owners know which allocations are optional, and game-authored profile selection already belongs to `QualityProfileAdvisor`.

## Consequences

- Synthetic callers can deterministically replay pressure, telemetry loss, rapid escalation, and low-water recovery.
- Optional admission and resident-trim recommendations are bounded but remain advisory; stale snapshots or concurrent admissions can still make the actual ledger reject work.
- Until consumers inject fresh measurements and act on recommendations, no runtime adaptation or physical-memory outcome is established.

## Validation

`python3 Scripts/test-capabilities.py` passed all 39 checks. A direct Core build and focused standalone harness executed the six policy test methods successfully using a local assertion shim. The normal `swift test -j 2 --filter ResourcePressurePolicyTests` invocation was stopped after SwiftPM scheduled 468 package build tasks, including JoltPhysics; the full package test suite and release build were not run.

## Reconsider when

Integrate one policy owner with fresh, explicitly sourced telemetry. Verify optional admission, retained live resources, teardown, pressure recovery, and transition bounds under repeatable workloads before claiming an applied runtime governor or changing capability maturity.

## Follow-up

[ADR 0148](0148-optional-sector-pressure.md) adds an opt-in consumer for caller-designated optional sector generations.
[ADR 0149](0149-native-resource-pressure-monitor.md) connects macOS pressure events to a host-sampled policy.
