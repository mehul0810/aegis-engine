# ADR 0094: Physical Mac capture bundle

- Status: Proposed
- Date: 2026-12-03

## Context

Offscreen timings, display capability snapshots, and short presentation interval captures are separate diagnostics. They do not yet prove a sustained interactive route, connect presented frames to rendered pixels, or compare the M1 Max and base M1 target configurations with a stable artifact format.

## Decision

Define a versioned, stdlib-validated bundle with three matched runs per hardware profile. Each run records source and binary identity, a hashed fixed-time route trace, the display and hardware report, per-frame CPU/GPU samples, presentation timestamps linked to rendered frame IDs, separate offscreen samples, resource and thermal samples, and paired internal/output PNG evidence.

The initial protocol uses a 60-second warm-up and a 180-second measurement window. The UTC route-start timestamps must establish non-overlapping windows in run order. M1 Max native 4K/60 and base M1 reconstructed 4K/30 are reported separately. This is evidence collection policy only: the report always leaves performance targets unverified, and it defines no quality floor or hitch pass threshold. Repeated presentations, dropped rendered frames, equal output hashes, and hitches remain explicit observations for baseline review.

## Alternatives considered

- Extend the existing presentation interval text file: it has no rendered-frame identity, per-frame CPU/GPU timing, or pixel association.
- Use one opaque binary capture: it complicates fixture review and field-level changes without solving the current producer gap.
- Treat a complete report as a target pass: no physical baselines or agreed failure thresholds exist yet.

## Consequences

- Synthetic fixtures can validate schema, joins, missing-data rejection, and report separation before a representative route is available.
- The native sample still needs a deterministic route producer and structured per-frame, pixel, and resource export before any physical bundle can pass.
- Future format changes must version the schema and preserve the distinction between offscreen samples, newly rendered frames, and actual presentations.

## Reconsider when

The representative route and capture producer are implemented, both target machines have repeatable baseline bundles, and the owner reviews explicit quality floors and failure criteria before runtime adaptation is added.
