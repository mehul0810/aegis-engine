# ADR 0145: Index pending engine jobs by prerequisite and readiness

## Context

[Issue #57](https://github.com/mehul0810/aegis-engine/issues/57) tracks the cost of filling a
bounded queue behind unresolved prerequisites. The previous scheduler rescanned pending
dependencies on every submission, even when no worker was free.

## Decision

Keep the API, QoS hints, worker limit, queue limit and declared working-set budget. Store
pending jobs by submission ID. Index each unresolved prerequisite by its dependent IDs and
order ready IDs in an indexed min-heap. Cancellation can remove any queued entry. The oldest
ready ID wins the next worker, including an older job that just became runnable.

Register edges and publish completion under the same scheduler lock. A successful job only
rechecks its direct children. On failure, collect reachable children iteratively and resolve
them in ascending ID order. This is topological because a job can depend only on earlier
submissions. A child with multiple failed prerequisites reports the first one it declared.
Keep removed jobs alive through unlock so capture destruction can safely read metrics.

For Q queued jobs and D prerequisites per job (at most 64), submission checks O(D) edges.
Ready insertion and removal take O(log Q) heap work. Hash operations are expected constant
time, with occasional resizing. Failure visits the affected edges and sorts the affected
IDs. A wide fan-out or a deep failure cascade can still occupy the lock for the entire affected
subgraph. The indexes require O(Q + edges) metadata outside caller estimates. The queue cap
and per-job dependency cap bound these counts. These are workload bounds, not hard deadlines.

## Measured evidence

On 12 December 2026, the [probe](../../Benchmarks/CPU/JobBacklog.swift) ran on an M1 Max
with 32 GiB and 10 active CPUs, macOS 27.0.1 and Swift 6.4. Run
`python3 Benchmarks/CPU/job-backlog.py` at the repository root. The
[driver](../../Benchmarks/CPU/job-backlog.py) compiles an optimized temporary copy with
timing around the submission lock. To reproduce the baseline, use the same probe and
driver with the scheduler source from `88f4c5e`. The candidate scheduler file SHA-256 is
`20c4e66ad4765a2bd5008453321ea3cb88d4cac8e5742c62be3655d4b06d5ed6`.

One of two workers waits on a gate. A serial producer adds 64, 1,024 or 4,096 blocked
jobs, then submits and awaits 32 independent jobs one at a time. The blocked scenario
uses a chain. The others share one prerequisite, with alternating cancellations in
the cancellation case or rotating QoS in the mixed case. Each size and scenario runs
five times. All 60 pairs matched successful and cancelled job counts and checksums.
The [baseline](../../Benchmarks/CPU/results/2026-12-12-m1-max-before.csv) and
[candidate](../../Benchmarks/CPU/results/2026-12-12-m1-max-after.csv) record nanoseconds.
Lock time excludes acquisition. Ready time measures submission, excluding execution.
Drain time spans gate release through result collection and shutdown.

The table shows medians of the five per-run percentiles in microseconds at 4,096 jobs.

| Workload | Submit p50 before / after | Submit p95 before / after | Lock p50 before / after | Independent submit p95 before / after |
| --- | ---: | ---: | ---: | ---: |
| Chain | 161.29 / 0.88 | 307.33 / 0.96 | 160.83 / 0.50 | 820.33 / 5.00 |
| Fan-out | 160.12 / 0.83 | 305.38 / 0.92 | 159.67 / 0.46 | 831.00 / 4.58 |
| Cancellation | 160.54 / 0.79 | 307.50 / 0.88 | 160.12 / 0.46 | 747.12 / 4.29 |
| Mixed QoS | 162.58 / 1.00 | 308.12 / 1.33 | 162.00 / 0.58 | 848.00 / 7.92 |

The 64-job cancellation case had a slower median post-release drain (327 to 410 µs)
and a faster cancellation phase (215 to 68 µs). Five sequential trials cannot isolate
the cause. Multi-producer contention, peak metadata cost, sustained gameplay, frame
delivery and independent consumer qualification remain unmeasured by this probe.

## Contention and failure fan-out

Run `python3 Benchmarks/CPU/job-backlog.py --contention`. This mode compiles the
unmodified scheduler. It does not read the serial producer's lock timer.
One or four concurrent producers submit 1,024 dependent reductions behind a
single gate, with two workers and 256 estimated bytes per dependent. One
warmup precedes five trials per condition. Each trial verifies the results
or all dependency failures, and zero outstanding jobs and reserved bytes.
The elapsed interval includes admission and collection. Drain measures gate
release through result collection, including dependency failure propagation.
The heap delta at the full-queue barrier includes handles, harness data and
other process allocations. It is a proxy for queue cost, not isolated metadata
or peak process footprint. The output is diagnostic and does not establish
throughput for an independently authored game.
