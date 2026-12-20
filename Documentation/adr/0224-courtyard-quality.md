# ADR 0224: Compare the same Courtyard frame before and after reconstruction

## Decision

Add an opt-in paired run to the existing residential temporal check. Render
the same immutable snapshot again with zero jitter and a native 3840 × 2160
HDR color and depth target. This costs 99,532,800 logical bytes in a separate
96 MiB allowance before driver alignment. Keep the original scaler limits
and six checkpoint controls intact. Serialize the reference after the scaler
and reuse its completed readback buffer. Both images use the same conversion
to display-referred SDR. The reference never feeds temporal history.

Compare decoded pixels for exact replay. Keep across-build tolerances,
operator-supplied registered photographs and physical profile evidence
separate. Sample adjacent temporal error only during the deck sequence,
without spanning cuts or the skipped pan frames.

The read-only verification workflow splits the Swift/debug and parser checks,
release and consumer checks, and sanitizer work into three independent jobs.
Keep the pinned panel builds together. Each runner uses its own build tree.
There is no shared cache, added trigger or deployment. The hosted smoke test
requires the residential route on Metal. It does not run native UHD tracing
or assume a hosted MetalFX capability.

## Consequences

Job durations can overlap. Queue time and total runner minutes can still
increase. A green workflow does not certify the artistic quality of a frame.
The [local review](../development/courtyard-house.md#visual-regression-review)
retains the failed comparisons and directs reviewers to missing evidence.
