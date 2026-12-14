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
