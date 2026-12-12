# ADR 0167: Retry sector submissions after queue saturation

## Status

Proposed for issue #53. This extends the asynchronous sector stream introduced
by ADR 0053.

## Context

A sector may share its job system with other work. A temporarily full scheduler
queue rejects submission synchronously, even though a later update can admit
it. Treating that rejection as a sticky loader error prevents the desired
sector from loading until a caller explicitly retries failures. A staging
reservation must also not remain charged while no job owns it.

## Decision

When submission itself throws `EngineJobSystemError.queueFull`, release the
staging reservation, mark the remaining eligible requested generations as
deferred, and stop submitting for that scheduling pass. The requested ordering
remains the admission priority. `usage.deferredCount` reports these generations.
Each later stream update retries once in order, and normal job retirement can
also schedule work. A request remains deferred while an earlier accepted job
uses the stream's concurrency allowance. Removing or replacing a request clears
its old deferred state. A runtime shutdown clears all deferred state.

Actual loader failures, including the same error thrown asynchronously by a
loader, remain sticky and are available through `loadError`. They are retried
only by the existing explicit `retryFailedLoads` option. Other synchronous
submission and budget errors retain their existing error behavior. Unadmitted
deferred requests have no job or staging lease. `waitForLoads` waits for
admitted work and does not wait for an external queue or resubmit a deferred
request. The owner must issue a later update. The native async route keeps
polling when a request remains deferred.

## Consequences and limits

Work is bounded by the validated requested sector count, and a full queue costs
at most one rejected submission per scheduling pass. There is no new timer,
worker or implicit retry loop. A caller that stops updating cannot rely on
queue-deferred requests progressing. The game still chooses its polling
cadence and handles persistent scheduler failure and loader errors. Queue
admission is not a promise of fairness among separate stream owners.

Regression coverage exercises a shared saturated queue, repeated updates,
request changes and cancellation, ordered retry, a loader that throws the same
error, explicit retry and staging/resident lease cleanup. These checks do not
qualify physical streaming performance or visible seam behavior.
