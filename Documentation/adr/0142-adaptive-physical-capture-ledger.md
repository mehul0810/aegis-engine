# ADR 0142: Version adaptive physical capture evidence

**Status:** Accepted for the synthetic capture contract; physical qualification remains open.

## Context

The v1 physical capture ledger binds each rendered frame to one internal size.
It remains useful for fixed native M1 Max reference captures and reconstructed
base M1 captures. The M1 Max adaptive 4K/60 target needs per-frame internal
dimensions, an explicit reconstruction declaration, and visual samples that
refer to the frame they actually inspect. `recordFreshFrame` runs before
command-buffer commit, while the ordinary drawable remains framebuffer-only,
so that call cannot establish decoded pixels from the newly rendered frame.

## Decision

Keep the run manifest at schema v1 and keep v1 frame-ledger semantics unchanged.
Add an additive v2 JSONL event contract for reconstructed M1 Max 4K/60. Freeze
the legal tier set to 1920×1080 (`balanced_1920x1080`, rank 0) and 2560×1440
(`quality_2560x1440`, rank 1). Require the declared reconstruction method and
fixed 3840×2160 output on every frame. A tier change must move one rank, carry
an explicit transition reason, wait at least five seconds after the previous
change, and stay within 36 changes per 180-second run. These are bounded
capture-policy limits, not production performance thresholds.

The profile evaluator gates fresh cadence on distinct rendered frame IDs that
were actually presented over the fixed measured interval. Callback interval
cadence remains diagnostic. V2 visual evidence uses a separate sparse
`visualSample` event bound to capture, frame, route-frame digest, presentation
token, tier, dimensions, output mode, and reconstruction method. The stream is
limited to two samples and a five-second post-window drain. Hosts supply the
sampled digests and pixel artifacts after GPU completion; the collector never
reads a drawable or performs full-rate readback in the presentation loop.

Use separate evaluator profiles for adaptive 4K/60 and the 8 GiB game-process
footprint on an M1 Max 32 GB. The latter applies only to process physical
footprint. It does not represent the base M1 8 GB host or combine process and
Metal allocation values.

## Consequences

The reader continues to accept v1 fixed-mode bundles. The v2 producer validates
frame-to-tier transitions and sample identity, and the reporter provides
per-tier measurements without changing accepted profile budgets. Synthetic
cross-language fixtures test the contract only. No physical reconstruction
method, performance floor, or visual baseline is qualified by this decision;
actual capture integration, rights-cleared runs, and human review remain
required before a physical profile can pass.

## Reconsider when

The host adapter can associate bounded post-completion samples with the exact
presented frame without changing framebuffer-only presentation behavior, or a
reviewed versioned sampling mechanism supersedes this v2 event shape.
