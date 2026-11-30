# ADR 0026: Configurable fixed-step simulation clock

## Status

Accepted. Implemented as an `AegisCore` utility and integrated with the street simulation.

## Context

`StreetSimulation` owned a fixed 60 Hz loop, a 100 ms frame-delta clamp, and a six-step catch-up bound. Those mechanics are useful for the sample, but keeping them embedded in one game-specific simulation makes the policy hard to inspect and reuse. A reusable clock also needs to report discarded time instead of silently presenting a bounded update count as full elapsed-time simulation.

## Decision

Add `FixedStepClock` to `AegisCore`. Each game selects a finite fixed interval, maximum accepted elapsed time per call, and maximum update count per call. `advance` returns the number of fixed steps, an interpolation fraction, a status for invalid or unrepresentable time, and separate dropped-time counts for the frame-delta, update-count, and accumulator-overflow cases. The `StreetSimulation` consumes the sample-friendly 60 Hz configuration; this is not an engine-wide rate or gameplay restriction.

## Alternatives considered

- Keep the loop embedded in `StreetSimulation`: smallest immediate change, but duplicates time policy across future simulation consumers.
- Add a full engine loop and scheduler: broader lifecycle and platform decisions do not yet have enough concrete consumers.
- Use an unbounded catch-up loop: risks unbounded per-call work after a stalled frame and gives no explicit overload evidence.

## Consequences

- Games can select their own simulation rate and bounded per-call work.
- Callers can distinguish elapsed time omitted by frame clamping, whole steps omitted by the configured work limit, and time that could not be represented by the accumulator.
- The accumulator stays within one fractional step after each successful advance.
- This utility does not provide wall-clock scheduling, event ordering, deterministic replay, system lifecycle, parallel jobs, hardware adaptation, or a policy for reconciling dropped simulation time with gameplay.
- The current sample retains its existing 60 Hz behavior for ordinary input and uses the same 100 ms and six-step bounds.

## Validation

Unit tests cover custom intervals, interpolation, frame clamping, the step-work bound, invalid values, accumulator overflow, and reset. Full `swift test` and release build are required before the change is considered verified. No GPU or game-performance claim follows from this clock.

## Revisit when

An engine-owned runtime loop or a second real simulation consumer needs a shared lifecycle, pause/time-scale policy, deterministic replay, or a measured overload response.
