# ADR 0169: Reserve physics memory, schedule active bodies and replace sector collision

## Status

Experimental for #13 and #75. Extends [ADR 0090](0090-physics-world-lifecycle-budget.md)
and [ADR 0168](0168-cooked-physics-and-wheel-contacts.md). The default execution
path remains serial.

## Context

Temporary allocation in the pinned Jolt solver assumes success. Returning a
null pointer or throwing from a worker after mutation would leave no safe
way to resume the same step. Each active world needs an arena before it
starts. Each loaded sector also needs a way to retain its current collision
until a replacement is usable.

## Decision

Use the existing PhysicsWorld and optionally supply a shared
[PhysicsScratchBudget and scheduling policy](../../Sources/Physics/Swift/PhysicsExecution.swift).

```swift
let budget = try PhysicsScratchBudget(limitBytes: 32 * 1024 * 1024)
let world = try PhysicsWorld(maxBodies: 128,
                             scheduling: .adaptive(maxWorkers: 2, minimumActiveBodies: 64),
                             scratchBudget: budget)
```

### Allocation

Each world and clone reserves 16 MiB before constructing native state.
The example admits two worlds across the shared budget. Local admission
failure throws capacityReached before native construction. Native admission
failure releases the local reservation. Teardown joins workers and destroys
the native world before releasing its reservation. The eight-world process
limit still applies to worlds with or without a shared budget.

The aligned arena is part of the checked native world allocation. The stack
counts alignment in its lifetime peak. The pinned Jolt TempAllocator contract
orders temporary allocations and reverse-order frees through job dependencies.
The hard guard still terminates on in-step overflow or an invalid release.
Reliable admission does not prove every possible 256-body update fits.
Body, job, cooked mesh, thread stack and external allocator costs are separate.

### Scheduling

An adaptive world admits at most four workers, shared across all physics
pools, and leaves room for the calling thread and one other logical CPU.
Thermal states above fair, Low Power Mode and low active CPU counts can
reduce the worker limit. Below the caller's active rigid-body threshold,
or when the entire pool no longer fits, Jolt steps on the caller. The
fixed-step interval and mandatory contacts are unchanged.

A pool releases its slots after 60 consecutive ineligible steps. A world
without workers retries admission after 60 eligible steps. Pool creation
and joining happen between updates and can affect tail latency. A partial
grant stays in place while it remains eligible. The counters report threads
available to Jolt, not simultaneous CPU utilization. This policy does not
coordinate with the separate core job system. Select thresholds from
measurements on the intended workload. The two-worker example is illustrative.

### Measured worker selection (#204)

The same number of active bodies can produce very different contact work.
An adaptive world may opt into a `PhysicsWorkerProfile` for a caller-defined
workload. Keep the legacy policy when there is no profile. Do not infer
costs from a device name or feed wall-clock samples into authoritative ticks.

Collect 15 matched runs per pool size, starting at serial and continuing
through a contiguous ceiling of one to four. Each run reports positive
mean and nearest-rank p95 tick nanoseconds. Use the same warmed ticks,
scene, hardware, engine and build settings. The caller owns workload
identity, measurement provenance and invalidation when any of these change.
The engine checks shape and values, and cannot authenticate sample origin.

```swift
let profile = try PhysicsWorkerProfile(runsByWorkerCount: measuredRuns)
let world = try PhysicsWorld(maxBodies: 256,
    scheduling: .adaptive(maxWorkers: 4, minimumActiveBodies: 64),
    workerProfile: profile)
world.applyWorkerProfile(nextRegionProfile)
```

The profile precomputes at most five choices. For each ceiling select
the lowest median run mean saving at least 10% against serial and with
median run p95 no more than 110% of serial. Prefer fewer workers on ties.
Use serial if none qualify. There is no per-tick sampling, sorting or
profile allocation. The active-body gate, caller maximum, CPU, power and
thermal ceilings still apply. Explicit serial worlds remain serial.

A profiled world starts serial, including on clone. An existing pool of
the exact size is usable immediately. Run on the caller alone while the
target differs. After 60 consecutive unused steps retire the old pool.
Only attempt an exact grant after 60 consecutive eligible steps at the
same new target. A refusal (including a partial process grant) resumes
the same tick serially and retries after another 60 eligible steps.
This preserves the four-worker process bound. Only update profiles between
steps. Record workload changes in replay when reproducing scheduling.
These are physics-local ceilings. Cross-subsystem arbitration remains #127.

Run `swift test --filter PhysicsWorkerProfileTests` and the release
admission controls. Then on a host admitting all four workers run
`.build/release/aegis-demo --snapshot-interaction-check --worker-costs`.
The headless check compares the 128-box grid, 16 stacks of eight and
the three-vehicle crossing convoy. Each has 15 rotated rounds at fixed
ceilings 0–4 followed by 15 selected runs. Exclude 60 warmup ticks, then
measure individual steps (including vehicle control in the convoy).
Check final box transforms and every convoy frame against serial.
Reject missing capacity, a mismatched admitted count, excess scratch
or divergent state. Discard partial CSV on failure. The admitted column
counts available workers, not simultaneous execution. Report selected
runs separately. The calibration threshold does not guarantee future
speedups or qualify production performance. The grid and stack protocol
in ADR 0090 instead measures the C bridge with 50 warmup ticks.

### Paired verification (#205)

For a borderline calibration, compare fresh observations before using its
recommendation. Run the release command on an idle host with the same
build, assets, hardware, power policy and workload throughout.

```sh
.build/release/aegis-demo --snapshot-interaction-check --worker-costs --paired
```

The existing command without `--paired` retains its 270 rows. The opt-in
run writes 366 CSV rows plus a header. Preserve row order, stderr verdicts
and exit status. Discard partial results after failure. Each scene follows the same sequence.

1. Freeze the recommendation from the existing 75 fixed runs.
2. Measure 16 **new** pairs in two blocks of eight. Each even round runs
   a serial control then the candidate. Each odd round reverses them.
   Use a new world each time with the same warmup, tick inputs, state
   comparisons and scratch bound. When serial already won, compare one
   worker as a diagnostic only. It cannot promote the serial choice.
3. Count a pair only when mean time falls by at least 10% and p95 rises
   by at most 10% against its own control. Require seven of eight passes
   in **each block and each order**. This repeatability rule does
   not estimate a statistical confidence interval. A single slow outlier cannot
   decide the result. Clustered misses can invalidate even 14/16 passes.
4. Run the resulting profile 15 more times. These observations do not
   influence selection. Replay the stack with shared dispatch contention
   using the same resulting profile (ADR 0175).

For an independent calculation from a fresh CLI run, use
`AEGIS_TEST_WORKER_PAIRS=1 python3 -B Scripts/test-demo-arguments.py .build/release/aegis-demo DemoArgumentsTest.test_paired_worker_costs`.
The test checks the decision against the CSV from that invocation.
A new calibration may choose a different count.

Pass paired measurements in execution order to
`profile.validate(holdout: pairs)`. For serial calibration supply an
empty array. Use the returned `profile` for execution.
Only the exact confirmed count can run in parallel. A ceiling below
that count, an inconclusive comparison or a serial calibration yields
serial execution. Invalid input throws before publishing a choice.
The caller must fall back to serial on error, keep calibration and
holdout samples disjoint, and retain the workload and build identities.
The API checks indices, declared order, worker count, positive timings
and sample bounds. It cannot verify the origin of supplied numbers.
Do not test another pool on the same holdout data. Remeasure on
configuration changes. A confirmation applies only to the sampled
conditions and does not guarantee a future speedup.

### Streamed collision

The [sector manager](../../Sources/Physics/Swift/PhysicsCollisionSectors.swift)
bounds pending and active IDs. Request a ticket before launching work, then
activate or cancel that exact ticket on completion. Superseding a request
invalidates its earlier ticket. Cancellation preserves the current body.
Unload removes the body and cancels pending work. Releasing the manager
also removes its owned bodies. Do not remove those bodies independently.

Mesh activation cooks a replacement and retires the old handle under the
same world lock. Reserve one spare body slot and enough estimated vertex
and index bytes for both versions. A failed cook or admission leaves the
previous mesh and ticket available for retry. The estimate excludes native
cooked memory and in-flight loader buffers. Static changes wake moving
bodies within 5 cm of the changed bounds so sleepers can lose support.
The caller still orders a complete simulation tick and selects mandatory
sectors. Load and decode asynchronously. Schedule synchronous cooking
outside time-critical steps and measure its cost.

## Validation and limits

- Run `swift test -c release --filter PhysicsExecutionTests` to compare
  128 bodies on identical 240-step motion inputs. The first 60 steps are
  warm-up. Compare all final positions within 1 mm. Inspect the actual
  worker count, selected steps and per-step p95 before inferring a benefit.
- Run `swift test --filter PhysicsCollisionSectorTests` for stale loads,
  cancellation, failed replacement, seam contact and sleeping body recovery.
- Run `swift run -c release aegis-demo --snapshot-interaction-check` to
  load two adjacent sectors through WorldSectorStream, rebase from a
  large coordinate, cross the seam and evict the old floor.
- The sample is synthetic. Independent game workloads, worst-case scratch
  proof, sustained thermal transitions, eviction hitch budgets and physical
  route review remain open.
