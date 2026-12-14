# ADR 0088: Add a bounded asynchronous engine job system

## Status

Accepted for the experimental Core runtime foundation. Implementation is not tested in this change.

## Context

World-sector loading had a bounded per-stream task count, cancellation, and declared byte
reservations, but there was no reusable executor for other engine work. The runtime plan calls for
bounded queues, dependency ordering, cancellation, QoS, and queue-latency instrumentation.

## Decision

Add `EngineJobSystem` to Core. A caller supplies a maximum worker count and pending queue size.
The recommended worker count is capped by the active logical processor count, with no claim of
performance-core placement. Jobs return typed `Sendable` results through handles, select a QoS,
and may depend on earlier jobs submitted to the same executor. Ready work preserves submission
order; unresolved dependencies yield to later independent work. Failed dependencies prevent
dependent operations from running.

Queue cancellation removes work before it starts. Running cancellation is cooperative, and
`shutdown()` cancels pending and running work and waits for running operations to return. Metrics
report queue size, completed outcomes, peak queue depth, and aggregate and maximum queue-wait time.
`WorldSectorStream` consumes the executor and keeps sector-byte reservations until each load
settles.

## Consequences and limits

The executor is not yet owned by `EngineRuntime`; consumers must await shutdown before releasing
resources used by jobs. Work-stealing, CPU-core placement, execution-time budgets, and memory
pressure integration are deferred until representative workloads provide evidence. Running
operations must check cancellation at bounded intervals. This implementation has not been built
or tested at the owner's direction, so the capability remains experimental and unverified.

## Optional priority scheduling

A caller can set `prioritizesQoS` before constructing an executor. Three dispatches
select the highest ready QoS, followed by one oldest ready job. This provides
progress for older ready work under sustained high-priority load while preserving
submission order within each QoS. Unresolved dependencies are not ready and do
not receive a dispatch guarantee until their prerequisites complete.

`reservedUserInitiatedQueueSlots` reserves queue capacity for urgent requests.
Queue and memory admission stay bounded. Reserved queue slots do not reserve
memory, preempt running jobs, or guarantee a deadline. A full memory budget can
reject urgent work. With both options left at their defaults, the executor retains
its original submission ordering and admission behavior.
