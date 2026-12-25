# ADR 0170: Deliver contacts after simulation and budget optional physics

## Status

Experimental. Extends [ADR 0169](0169-physics-admission-scheduling-and-streaming.md).
No maturity change or game certification follows from the lab tests.
The split-stack layout and per-block limit below are superseded by
[ADR 0231](0231-contiguous-physics-scratch.md).

## Context

Jolt callbacks can execute on workers with body locks held. A gameplay response
may remove the same body, allocate debris or change a controller. Solver jobs
also assume that temporary allocations succeed. Neither game callbacks nor
on-demand heap growth belong in those jobs.

## Decision

Serialize complete ticks on the consumer's simulation executor. Plan optional
work first, check scratch recovery, apply controller inputs, advance the world
once, then drain contacts and update visual poses. Individual operations are
locked. Multiple operations do not form an atomic game tick.

- Enable contact delivery once before simulation. The native buffer stores at
  most 4,096 observations. Drain between steps for gameplay. If a batch loses
  observations, discard the whole batch and rebuild tracked overlaps. End events
  carry the previous body's identity even after slot reuse. Handles may be stale.
  Closing speed is measured before solving. It is not a measured impulse.
- [Vehicles](../../Sources/Physics/Swift/VehicleController.swift) sample four
  stationary or kinematic road contacts and validate the cumulative chassis
  velocity before applying any wheel impulses. The consumer supplies road
  friction as one value or per supporting ray via `frictionAtContact`.
  Sample an immutable road state. Invalid values outside 0...4, nonfinite
  values and thrown errors abort the tick before drivetrain or chassis
  changes. These are contact coefficients, not a calibrated wet tire model.
  Virtual character floor snap is adjustable independently of slope
  and stair limits. Seat clearance tests solid bodies, excluding virtual actors.
- [Ragdolls](../../Sources/Physics/Swift/RagdollSkeleton.swift) use a parent-first
  tree of 2 to 64 caller-owned bodies with swing and twist limits. Close the
  skeleton before removing its bodies. Pose blending produces local visual
  transforms. It does not drive the solver toward an animation.
- [Breakables](../../Sources/Physics/Swift/BreakableAssembly.swift) replace a
  stationary box with up to eight authored fragments. Insufficient optional
  grant removes the collider without debris. A failed staged allocation rolls
  back. CompliantProp exposes one axis of damped displacement for visual use.
- [Optional work](../../Sources/Core/OptionalWorkOrchestrator.swift) partitions
  one pressure decision across optional boxes and a sector request. A consumer
  supplies CPU time relative to budget and byte estimates. Missing CPU data
  stops promotion. Mandatory bodies remain outside the LOD registry. Demotion
  retains pose and linear velocity, with no angular or contact history.

## Consequences

A world keeps its original 16 MiB arena. Before stepping, reserveScratchOverflow()
can acquire another 16 MiB stack against both the process cap and any shared
budget. The eight slots still total at most 128 MiB of solver scratch. A funded
clone needs two slots too. Allocations that cross the primary working limit use
the second stack until it unwinds. A small configured limit can exercise this
path without constructing a pathological scene. Without a second arena a lower
watermark uses the remainder of the primary arena.

For a single center-of-mass impulse tied to the next tick, use
`PhysicsWorld.step(seconds:applyingImpulse:to:)`. It checks solver admission,
applies the impulse and advances under one world lock. A capacity refusal
leaves the tick, velocity and contact timeline unchanged. The caller can
restore its grant and resubmit that input once. Commit game-side input
consumption only after success. Separate `applyImpulse` calls remain immediate.
There is no rollback of an update that fails inside the native solver.

If needsScratchRecovery is true, the previous operation completed. Raise the
working limit to at least peakScratchBytes before another solver operation.
Do not retry the completed call. A single block must fit one arena. Exhausting
the final stack or violating LIFO order is still fatal. Dense contact table
overflow, general heap exhaustion and process isolation remain separate risks.

## Verification

Run swift test with AEGIS_TEST_PHYSICS_SOAK=1, swift build -c release and
the release aegis-demo --snapshot-interaction-check. The
[contact and reserve tests](../../Tests/Physics/ContactDeliveryTests.swift)
force spill, reject incomplete delivery, reuse body slots and fracture without
debris. The sample uses synthetic budgets. Production qualification still needs
an independently pinned consumer, measured routes, handling and animation
review, dense-scene fault tests and physical hardware evidence.

## Extended same-build replay

Run `AEGIS_TEST_PHYSICS_SOAK=1 AEGIS_TEST_PHYSICS_LONG=1 swift test -c release --filter PhysicsSoakTests`
for three independently recreated worlds of 10,800 fixed steps each. Each world
simulates 180 seconds, with periodic impulses and 120 warm-up steps. Four stationary walls keep rolling bodies on the finite floor in this extended profile. The replay
compares final body and controller positions within 0.0001 metres. The reported
timing and scratch peak describe the first world. This measures synthetic
simulation time and scratch usage, not sustained wall-clock load or process RSS.

## Concurrent contact replay

The same opt-in suite also runs two waves of two independent serial-solver
worlds. Each replays 600 fixed ticks with 64 dynamic bodies, a floor and a
capsule. Both worlds share a two-arena scratch budget. Reject a third
reservation before each wave and require zero reserved bytes after each
teardown. Compare contact counts at every tick to a separate serial replay,
reject discarded events, foreign bodies or mismatched ticks and compare
final positions to the same 0.0001 metre per-axis tolerance. The measured
loop intervals must overlap. This checks concurrent world lifetime and
contact delivery without claiming simultaneous CPU execution, process
memory recovery or deterministic contact ordering.

## Shared ledger observation

`PhysicsScratchBudget.snapshot` samples its limit, current and peak reserved
bytes, and count of locally rejected admissions under one lock. The peak counts
capacity granted before a later native admission failure, and remains visible
after world teardown. The rejection count saturates at `UInt64.max` and does not
include process-slot or native allocation failures. It is a reservation ledger,
not a measurement of heap allocation, committed memory or physical RSS.
