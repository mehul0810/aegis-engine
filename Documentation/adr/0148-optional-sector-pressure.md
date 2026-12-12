# ADR 0148: Apply pressure decisions to optional sector generations

## Context

[Issue #4](https://github.com/mehul0810/aegis-engine/issues/4) needs an owner
that can act on [pressure decisions](0139-replayable-resource-pressure-policy.md).
Only the consumer knows which generations must remain available for a visible
scene, collision or an active transition.

## Decision

The opt-in [stream update](../../Sources/Core/WorldSectorStream.swift) accepts
required requests, optional requests in descending priority and a fresh decision.
The consumer explicitly permits eviction of the listed optional generations.
List both sides of a mandatory transition as required until the handoff is safe.
As with the original update, omitting a generation drops it from the desired set.

The combined lists must form a valid window. Check the count before concatenation
and validate all generations, including deferred ones, before changing state.
Keep required requests first. A reduction scans optional residents from lowest
priority upward. New optional work scans from highest priority downward. Skip
whole generations that exceed the remaining allowance in either direction.
Each update shares one optional admission ceiling across new work, even when
the scheduler will start those loads at different times.

Missing telemetry blocks new optional work. A matching pending reservation
survives a deferral unless pressure is observed. Observed pressure cancels
optional loads through the existing [stream lifetime rules](0146-shared-sector-reservations.md).
Their staging bytes remain charged until retirement. Recovery requires the
caller to resubmit the desired set with a new decision after the configured
low-water samples and cooldown. Use one decision per update and coordinate
allowances across streams.

The returned target describes selection. Actual admission still depends on
the scheduler, ledger and payload validation. Check payloads and load errors
before activation. The original update remains independent of pressure.

## Evidence and limits

[Stream tests](../../Tests/Unit/WorldSectorStreamTests.swift) inject warning,
critical, missing and healthy observations. They exercise generation priority,
runtime-owned jobs, oversized items, invalid deferred requests, noncooperative
cancellation and delayed recovery. No live OS pressure listener, GPU eviction
or physical memory recovery claim follows from these synthetic tests.
