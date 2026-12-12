# ADR 0146: Reserve sector payloads against a shared budget

## Context

A stream already bounds its outstanding requests and its local window. Two streams
with separate windows can collectively exceed a consumer's memory allowance.
[Issue #4](https://github.com/mehul0810/aegis-engine/issues/4) calls for tying
the [phase ledger](0089-phase-aware-resource-residency-accounting.md) to real owners.

## Decision

A consumer can pass the same `ResourceResidencyBudget` to several
[streams](../../Sources/Core/WorldSectorStream.swift), including runtime-owned streams
and the [validated generation factory](../../Sources/Core/WorldSectorGeneration.swift).
Original entry points continue to use just their local limits. Each stream first checks
its own window and load slots. Before job submission it charges the request's declared
resident bytes as both the logical size and the estimate of payload staging space.

The loader writes to a single-use slot. The job handle carries only completion status,
so it cannot keep a discarded payload alive. Cancelled work retains its staging charge
until it settles, even if the owning stream disappears. Validation and promotion to
the resident phase must both succeed before publication. Rejected submissions, errors,
obsolete results and failed promotions return their reservations. Each retained
generation keeps a separate lease until eviction or stream destruction. A runtime
stop prevents late publication. A retained stream that still owns a readable window
continues to account for it. Clear the window before stopping the runtime if no readers
remain, or release the stream when the last reader finishes.

A denied load records a per-request error. The consumer may free capacity and retry
with `retryFailedLoads: true`. No automatic retries or implicit eviction of required
content occur. The existing pressure policy can read these ledger snapshots. Callers
still decide which work is optional.

## Evidence and limits

The [sample](../../Samples/NativeWindow/AsyncSectorRouteLoads.swift) configures two
staging slots and three total sector reservations. Its headless checks compare
the ledger with the settled window. The [tests](../../Tests/Unit/WorldSectorStreamTests.swift)
cover two competing streams, pressure recovery, exact-limit retry, rejection before
execution, destruction of rejected payloads, generation overlap, cancellation and
shutdown. Existing window and job caps still apply.

The stream owns only its declared payload reservation. Loader scratch, external
payload references, the sample's initial tile, and submitted GPU work require their
own accounting. The ledger does not measure physical memory. The sample's mesh
budget is separate. Process and Metal readings can overlap on unified memory.

## M1 Max sample evidence

On 12 December 2026, three release runs of `aegis-demo --streamed-sector-route-report`
on each side of this change used the same 128 × 128 offscreen fixture and eight cycles
per run on an Apple M1 Max with 32 GiB. The baseline was `4865363`. Across all six
runs, all 33 checkpoint IDs, pixel hashes, mesh handles and logical mesh byte counts
matched. The sample checks the stream ledger against local usage after loads settle.

| Measurement | Baseline | Shared budget and sample checks |
| --- | ---: | ---: |
| Median of per-run median load settlement | 0.1715 ms | 0.2083 ms |
| Median of per-run p95 load settlement | 0.3330 ms | 0.3427 ms |
| Peak logical mesh bytes | 840 | 840 |
| Peak Metal allocated bytes | 966,656 | 966,656 |
| Metal allocated bytes after teardown | 802,816 | 802,816 |
| Process footprint increase from first to last reset | 208–320 KiB | 240–352 KiB |

The candidate includes an extra window usage read in the headless settlement check.
These short runs cannot separate its cost from accounting or scheduling variation.
They establish neither long-duration memory stability nor physical pressure recovery.
