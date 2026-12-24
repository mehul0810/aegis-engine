# ADR 0175: spend adaptive admission budgets only on feasible work

**Status:** accepted for the experimental shared optional-work planner.

## Context

The shared planner divided one memory-policy ceiling between optional physics and sector streaming before checking whether physics could change a body on the current update. A zero change budget or a physics set already at its active target could therefore reserve estimated bytes without admitting a body. The smaller remainder could defer streaming even when the physics owner could only retire or reprioritize existing bodies.

Apple describes `MTLDevice.recommendedMaxWorkingSetSize` as an approximation of the GPU resource footprint that avoids affecting runtime performance, and exposes current Metal allocation separately. `ProcessInfo.thermalState` describes a system condition that should reduce resource use. These signals help characterize the machine, but they do not measure a game-owned optional object's admission cost or make a reservation for a subsystem. The engine keeps those measurements separate and continues to use caller estimates plus the residency ledger's actual admission as the authority.

## Decision

Only include a physics admission estimate when the current target has a free active slot and the physics owner can perform a change. If the active set is at its target, allow bounded LOD retirement or reprioritization without charging for a body that will be created on a later update. That later promotion must obtain a fresh admission grant. Excess active bodies still receive only the configured bounded removal count.

Return the streaming owner's actual share as a narrowed `ResourcePressurePolicy.Decision`. The decision cannot expand the policy's original ceiling, and it preserves independent resource-reduction requests. A zero CPU-driven grant defers new streaming work while retaining current residents; it does not invent a memory-pressure eviction request. `WorldSectorStream` still owns resident selection and leases, and its ledger admission remains authoritative.

## Consequences

- A physics request that cannot make progress no longer consumes bytes needed by an eligible streaming request.
- LOD can retire a superseded optional body before attempting a replacement, with the replacement charged on a later plan.
- Streaming consumers can apply the orchestrator's shared grant through the existing pressure-aware owner API.
- Arbitration remains experimental. It has no GPU-time, storage-throughput, or freshness window of its own, and it does not qualify an authored game route or physical performance tier.

## Validation

`OptionalWorkOrchestratorTests` covers the zero-change and full-active-set cases against a competing streaming request. `ResourcePressurePolicyTests` verifies that a narrowed owner grant preserves independent trim requests and cannot widen a pressure deferral. The native interaction replay sends the plan into both optional physics LOD and the sector-stream owner, verifies that CPU pressure defers a new sector while retaining the loaded one, and keeps the mandatory physics body unchanged.

## Sources

- [Apple: `MTLDevice.recommendedMaxWorkingSetSize`](https://developer.apple.com/documentation/metal/mtldevice/recommendedmaxworkingsetsize)
- [Apple: `ProcessInfo.thermalState`](https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.property)

## Reconsider when

The shared policy gains fresh GPU and storage measurements, cross-subsystem replay covers cancellation and recovery, and an independently pinned game verifies its fixed and adaptive outcomes on the required physical hardware.

## Coordinated admission v1

OptionalWorkOrchestrator.Coordinator accepts the oldest monotonic timestamp of a
synchronized measurement set. Normalize CPU critical path, GPU time and storage
against separate frozen budgets using the configured warning fraction. The higher
CPU or GPU fraction controls optional detail. Thermal limitation requests critical
reduction. Missing or saturated storage suppresses streaming demand before memory
partitioning. Missing shared inputs or replayed timestamps stop new admissions.
Two consecutive fresh healthy load samples reopen the shared gate. Memory has its
own recovery policy. Revalidate timed grants on application.

Keep one coordinator per session and mandatory work outside these optional grants.
This opt-in API does not sample devices, estimate energy, apply renderer quality
or establish representative multi-owner throughput.

## Renderer coordination

The detailed coordinator reports the bottleneck together with the existing physics
and streaming grants. CPU-only or storage-only pressure does not request a quality
reduction. GPU, memory and thermal pressure can request one adjacent authored rank
down to the caller's quality floor. A manual preference can request a lower rank.
Recovery waits for two distinct healthy samples and a caller-configured cooldown.
Missing telemetry invalidates an unstarted offer and holds the current profile.

The renderer supplies the conservative additional memory needed while the old and
new profiles coexist, acquires that reservation through its own ledger, and then
passes the offer and reserved byte count to `beginRenderTransition`. It must retain
the reservation through creation and retirement as appropriate. A superseded,
expired, underfunded or concurrent offer is refused. On successful construction,
`finishRenderTransition` accepts the same offer and returns the rank the renderer
can publish. A callback for another offer or a time before begin leaves the active
transition untouched. Failure
returns no rank, so the renderer keeps its last working generation. The byte count
is a caller assertion and this policy does not validate or own a ledger lease.
New pressure, unavailable telemetry or a repeated timestamp invalidates a pending
upgrade. The renderer can poll `isRenderTransitionValid` and must discard a
successfully prepared replacement if `finishRenderTransition` returns no rank.
The game remains responsible for providing supported measured profiles in rank
order and for treating mandatory work independently. A session serializes all
coordinator calls and holds a separate coordinator for each renderer.

The offer issue time is a lower bound for beginning work. Expiry uses the oldest
input timestamp. A changed active rank or a preference below a pending upgrade
invalidates that offer. Late upgrades require a new evaluation even if the renderer
finished preparing the target. A pressure-driven downgrade may still complete.
Use `swift test --filter OptionalWorkOrchestratorTests` for transition replay and
`.build/release/aegis-demo --snapshot-interaction-check` for a shared simulation,
sector and Metal target allocation exercise. The latter skips allocation on hosts
without Metal.

## Sharing runtime dispatch capacity with physics (#127)

Use a runtime-owned job system for both the sector stream and the authoritative
step. A queue snapshot alone cannot reserve capacity against a later submission.
The running step already occupies one job slot. Under the same scheduler lock
that dispatches load jobs, borrow at most the unoccupied slots for synchronous
physics workers. Return them on success, cancellation or error and immediately
reconsider queued work. Existing job retirement covers the step and its joined
helpers. Sleeping pool threads do not reserve scheduler slots between ticks.

```swift
let tick = try runtime.submitPhysicsStep(
    decision: decision, maximumWorkers: 4,
    estimatedMemoryBytes: PhysicsWorld.rigidStepScratchBoundBytes,
    now: { DispatchTime.now().uptimeNanoseconds }
) { limit in
    try world.step(seconds: 1 / 60, sharedWorkerLimit: limit)
}
let admitted = try await tick.value()
```

Use the same monotonic clock for `Coordinator.evaluateDetailed` and dispatch.
Serialize decisions and ticks per world. Submit the latest decision. The runtime
checks its issue time, telemetry age, bottleneck and held pressure at execution.
It cannot detect a superseding decision still within the age limit. Missing or
expired telemetry, pressure or no spare slots gives a zero ceiling. This still
executes the tick on the caller. A closed scheduler cancels before admission.
After synchronous work starts, return its committed outcome even if cancellation
races with completion. If a waiter cancels, inspect the original handle before
retrying. A rejected submission has not executed.

The operation must obey the grant, join all helper work before returning and
never wait for another job on this scheduler. Declare the full estimated job
working set. Existing physics reservations, local power limits, active-body
gates, measured selection and process limits remain authoritative. A grant
can exceed the number of workers admitted. Running jobs, granted helper slots
and actual CPU participation are separate quantities. This policy bounds
shared dispatch for cooperating owners, not physical cores, unrelated
executors or GPU work.

Run `swift test --filter EngineRuntimeTests.testPhysics` and the release
`aegis-demo --snapshot-interaction-check --worker-costs` check from
[ADR 0169](0169-physics-admission-scheduling-and-streaming.md). The latter
keeps its calibration CSV on stdout. After calibration it compares every
stacked body with a serial world for 220 ticks. Four synthetic sector loads
hold four of five dispatch slots during ticks 61–120. The exact worker
pool must retire and recover after the existing 60-step windows. Injected
expiry at tick 181 and CPU pressure at 182 require serial fallback through
183. Check 224 successful jobs and zero job bytes and residency leases
after drain. The stderr summary reports the measured profile choice, which
can be zero. Suspended loads demonstrate slot contention only. They do not
measure storage throughput, sustained CPU utilization or frame delivery.

The shared physics check passes the same rigid scratch bound to job admission
and to `step(seconds:sharedWorkerLimit:scratchBudgetBytes:applyingImpulse:)`.
A CPU grant cannot override a short scratch grant. Refusal precedes impulse,
worker selection and contact delivery. Local power limits still apply.

The same replay also runs in a fresh world with two capsules. It alternates
one-character and batch movement using the two `step(seconds:moving:…)`
overloads that accept `sharedWorkerLimit` and `scratchBudgetBytes`. Supply
`PhysicsWorld.characterStepScratchBoundBytes` to both the runtime and
the step. A negative limit rejects the tick before movement. Zero permits
serial execution. The return value is the number of helpers admitted to
the rigid update, independent of the number of capsules submitted.

Compare both capsules and every dynamic body with the existing serial
entry points on all 220 ticks. This second workload uses the local
adaptive policy without borrowing the rigid-only calibration. Require
the same contention, expiry, recovery and drain checks. These checks
cover admission and replay. Native allocator exhaustion remains separate.

A pending render downgrade is invalid if a newer valid rank range raises
the minimum above its destination. Lowering the minimum later cannot revive
that offer. Retire it, observe the normal cooldown and acquire a fresh grant.

## Measured checkpoint windows (#127)

Use one coordinator and one frozen `TimingBudgets` per ordered workload.
`evaluateMeasured` accepts elapsed nanoseconds from work wholly contained
in a caller-owned monotonic window, from `startedAt` through `now`. Join
completed GPU work by frame identity. Never subtract device timestamps
from CPU timestamps. The caller samples thermal state and the residency
ledger inside this window. The coordinator checks the ledger timestamp
and duration bounds. It cannot verify the provenance of a duration.
Results expire from the window start. Begin the next window strictly
after the previous end, including after an unavailable observation.
Missing signals, impossible or zero durations, overlap and expiry withhold
new optional admissions. Ratios saturate at the existing ceiling of ten.
Storage pressure alone blocks optional streaming and worker headroom
while leaving the physics body budget independent.

Run `aegis-demo --streamed-sector-route-report --feedback` on a Metal
device. Compare stdout with the unmodified command using
`python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal DemoArgumentsTest.test_streamed_sector_feedback`.
Require all 33 ordered frame identities and SHA-256 readbacks to match
across eight cycles at 128 × 128. Each stderr JSON line joins the same
frame to the following observations.

- Allow 4 ms for the slowest update after the load drain through capture.
  Movement before the drain is outside this peak.
- Allow 8 ms for the completed GPU command including readback and 20 ms
  for load settlement including scheduling and any decode or cache hits.
- Limit window age to 250 ms from the start of the drain. Warn at 80%
  and treat serious or critical system thermal state as limiting.
- Use the route mesh ledger with low, warning and critical thresholds at
  half, three quarters (rounded up) and all of its estimated byte limit.
  Evaluate a 512-byte optional tile request with no body demand or rank
  change. Require two healthy CPU/GPU/thermal samples after overload.

These are shadow decisions. They never change mandatory sector loads,
reserve the optional tile or launch workers. They do not establish disk
throughput, system memory pressure, energy use, visible presentation,
whole-route CPU cost or a performance qualification.

### Applying the grant to an optional sector

Use `aegis-demo --streamed-sector-route-report --prefetch` instead of
`--feedback` to exercise one real stream owner. Before each of eight
outbound trips, keep sectors 0 and 1 required and request sector 2 as
an optional 512-byte generation. Submit the latest decision once. Pass
a nonblocking clock using the same timebase to `WorldSectorStream.update`.
The stream checks the issue time and grant expiry on its actor before
selection and again before each new optional reservation. Returned targets
can include deferred selections. Optional requests that could not start
during this update need a new decision. Completion of a required load
cannot grant a delayed reservation. Required loads keep scheduling.
The payload ledger still enforces reservations. The renderer
ledger supplies a pressure signal only. Never add overlapping usage totals.

The replay waits offscreen for each admitted load. It checks the grant
before and after the actor hop, validates retained required payloads and
lease counts, and keeps sector 2 out of the visible set until the normal
handoff. Denial or expiry leaves the ordinary required load at the next
seam. An admitted load that fails validation fails this diagnostic.
Compare all 33 frame digests and the eight additional stderr outcomes
using `DemoArgumentsTest.test_streamed_sector_prefetch` with `--with-metal`.
The mix of grants depends on the measured run. Use
`WorldSectorStreamTests.testMeasuredGrantAtActorAdmissionPreservesRequiredAndReleasesPrefetch`
for fixed early, expired, pressure, recovery and release controls. This
does not measure latency savings or change interactive scheduling.

### Nonblocking sector admission (#127)

Run `aegis-demo --streamed-sector-route --prefetch` to opt into the same
stream actor on the keyboard route. The default route is unchanged.
`--streamed-sector-route --window-smoke --prefetch` uses the existing
short replay behind other windows. Start from the boot tile without
suspending the CLI before entering AppKit. A main-run-loop timer bounds
the probe even when the calling task occupies the main dispatch queue.
An occluded window with zero timestamps still fails. Require three positive presentations
with distinct replay identities and one admission decision. This short
probe does not exercise a crossing or establish a frame rate.

The opt-in native mesh stream pairs one update duration with its next
submitted scene command. Its single-slot completion record contains only
timings. A late completion cannot overwrite a newer sample, even after
consumption. The next update checks for a settled required window and
consumes at most one decision for that window. The same budgets apply,
with one update instead of a peak, and settlement from the required
request to observed readiness. This interval includes polling delay.
Missing or invalid observations cannot start new optional work.

At either endpoint, offer the one missing tile to the existing polling
task. The frame callback never waits for the stream actor, loader or GPU.
Keep the visible mirror limited to required generations. If a speculative
load fails, retry once when the generation becomes required. A superseded
refresh must preserve the retry across reset. The headless
`--async-sector-route-check` rejects the starting tile on the speculative
attempt and holds the required retry during reverse traversal and reset.

Run `aegis-demo --streamed-sector-route-report --async-prefetch` for
the offscreen eight-trip comparison. The replay joins the scheduling task
outside the frame callback and retains the existing seam drains.
`DemoArgumentsTest.test_streamed_sector_async_prefetch` requires 16 ordered
endpoint decisions alternating sectors 2 and 0, no admission on zero
grant, and identical frame identities and digests at all 33 checkpoints.
An admission records selection without deferral. It does not prove that
a load finished before movement or saved time. Physical display, input
latency, actual storage throughput and sustained hardware profiles need
separate evidence.

### Promoting prefetched generations to required service

The same ordered requests can change from optional to required. Always
install the required window even when the selected list is unchanged.
`WorldSectorStream.updateRequired(_:retryingFailureOf:)` observes prior
state and installs the window in a single actor turn. Its bounded result
has one entry per input in order. An invalid window throws before retrying
or changing residency. Only the named retained failure is eligible for
retry. The full request must match, including origin and byte estimate.

| Prior load | Meaning at required handoff |
| --- | --- |
| `absent` | No identical request in the previous selection |
| `waiting` | Selected, awaiting capacity without a matching active job |
| `deferred` | Selected, awaiting resubmission or renewed admission |
| `loading` | The matching job is still outstanding |
| `resident` | Validation and publication finished before the actor processed the handoff |
| `failed` | A previous attempt failed for that exact request |

A matching in-flight job remains the owner. If it fails after handoff,
the sample uses its single retry for that request. Do not retry unrelated
failures. Both prefetch modes now install the required window. The
asynchronous report adds `priorLoad`, `generation` and `requiredFrame` to
each stderr decision after verifying the required manifest, installed
handle and placement. The frame ID identifies the next measured middle
checkpoint. Verify it against the completed readbacks in stdout. This
evidence describes stream residency at actor handoff. It cannot establish
time saved, visibility of an individual pixel or physical presentation.

Run `swift test --filter WorldSectorStreamTests` and
`python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal DemoArgumentsTest.test_streamed_sector_async_prefetch DemoArgumentsTest.test_streamed_sector_prefetch DemoArgumentsTest.test_async_sector_route_waits_at_each_seam_and_resets`.
Require all 16 decisions to match their subsequent frames and the two
directions to alternate. Keep the original 33 baseline readbacks.
