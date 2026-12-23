# Runtime foundations

Build narrow components around the same first authored route. Do not start a general framework that has no consumer. The items below are implementation targets rather than claims about the current lab.

| Area | Deliverables | Acceptance |
| --- | --- | --- |
| Core | The experimental [`EngineRuntime`](../../Sources/Core/EngineRuntime.swift) owns a dependency-ordered [`EngineSubsystemRuntime`](../../Sources/Core/EngineSubsystemRuntime.swift), an optional bounded job executor, and bounded registered references. The generic snapshot host uses [`NativeHostLifecycle`](../../Sources/Platform/NativeHostLifecycle.swift) to close frame admission, wait for Metal command retirement, drain jobs, stop subsystems in reverse dependency order, and then release runtime references. Native street-host integration, validated engine configuration, structured runtime errors, bounded typed events, byte-level resource ownership, and native capability/version contracts remain open. | Synthetic tests cover startup rollback at each host graph stage, rejection after stop-admission, timeout retention, late completion isolation, reverse teardown, and repeated session restarts with stable counters. A physical native-window close/resize/reopen check, long-duration process footprint, and warmed live-resource stability remain unverified. |
| Memory | Core has an experimental phase-aware ledger for caller-estimated decode peaks, staging, resident resources, in-flight retirement, aggregate logical bytes, and a bounded live-lease count. It reports process physical footprint and Metal device allocation separately without attributing or adding them. The [measured pressure monitor](../adr/0152-measured-memory-grants.md) can divide one optional allowance across owners. The [sector stream](../adr/0146-shared-sector-reservations.md) can share staging and resident reservations across windows. Opt-in paths charge mesh decode and upload estimates. A host can apply pressure decisions to trim optional sectors and reduce GPU detail. See the [mesh reload check](../development/mesh-reload-check.md) for the limits of the measured evidence. | Profile sustained workloads on M1 Max with 32 GB unified memory. Record allocation and pressure levels separately, stress boundary/resize overlap and cancellation, and repeat lifecycle leak checks with measured high-water and recovery traces. |
| Jobs | Core provides an experimental [`EngineJobSystem`](../../Sources/Core/EngineJobSystem.swift) with a processor-capped worker budget, bounded pending queue, per-job QoS, same-system dependency ordering, cancellation, queue-wait counters, optional elapsed execution metrics, and bounded drain diagnostics. [`EngineRuntime`](../../Sources/Core/EngineRuntime.swift) can own it and gates submissions through the running session. [`WorldSectorStream`](../../Sources/Core/WorldSectorStream.swift) can submit through that runtime or an injected standalone scheduler. Representative queue latency and throughput remain open. Do not assume direct control of performance-core placement. | Tests cover dependency failures, queued and running cancellation, timed drain retention, repeated drain waiters, and late sector-load cancellation across session restart. Representative performance and physical-host lifecycle evidence remain open. |
| ECS | Generational handles, archetype/SoA chunks, cached queries, deferred structural changes, declared access, versioned serialization and active/dormant/streamed-out states. | Reject stale handles; prove safe destruction, deterministic transitions and no avoidable steady-state allocations. Test 10k registered, 100k synthetic and 1m dormant/mixed long-term; active counts are separate. |
| World streaming | The game supplies the desired set to a synchronous, budgeted `WorldSectorWindow` in Core. Total world extent and coordinate range are game-defined; the engine must not impose a global map-area or world-coordinate maximum. Keep the current bundled storefront route working while introducing deterministic multi-segment synthetic fixtures. | Validate a 500 m synthetic route as one test fixture, then a larger multi-segment fixture without treating either size as a ceiling. Exercise connected navigation/collision, load/unload boundaries, continuity and a visible native route. Compare increasing total world extents while holding the active streaming window fixed; resident memory and per-frame work should follow explicit game-selected budgets, not total map size. Preserve local caps on each file, asset, sector, decompression, active entity/work set and allocation. The current `StreetPack` is lab-only: 32 KiB, at most 64 buildings and 8 interiors, a 256 m footprint, and ±1,024 m coordinates. It is not the general world API and those bounds must not be promoted to engine-wide world limits. |
| Skeletal animation | Provide a generic consumer hook for an original game-supplied rigged player, without engine-owned or private game assets. Core now validates skeleton identity, joint order, transforms, and bounded skin influences and evaluates bind-relative palettes. GPU deformation, pose update ownership, and reset still need runtime integration. | Use a public synthetic rig and a non-box test actor. Validate malformed rigs and weight bounds, animated silhouette and motion in the renderer, camera/collision separation, lifecycle reset, and a visible native small-route run. Until then the box player is a lab placeholder and no rigged-player API is considered available. |
| Math | SIMD vectors/matrices, transforms, quaternions, bounds, ray tests, interpolation and conversions as needed. A bounded `WorldPosition` foundation now stores finite absolute metres in Double precision and converts relative to a nearby origin into caller-budgeted Float coordinates. | Check conventions, precision loss and invalid/boundary inputs. The sector window uses game-defined origins to verify local placement. The generic scene uses per-view origins; validate simulation, asset placement and renderer continuity across sector boundaries. |

## Game-owned interaction ticks

The native street host can start from `NativeStreetInitialCheckpoint` via
`NativeStreetPresentation.withInitialCheckpoint`. It validates the bounded
`StreetSimulation` record against the game-supplied content ID, completed tick
and runtime clock before starting. Its first frame input exposes the restored
snapshot before consuming queued controls; this does not establish presentation.
An opt-in `NativeStreetCheckpointCapture` requests a bounded value after all
accepted steps, neutral input processing and the game update for a frame. It
returns the completed tick, snapshot and exact simulation bytes; a nested frame
is rejected before reading input. Capture callbacks run on the main actor, so
the game must stage matching game-owned state and schedule durable I/O elsewhere.
An unchanged tick does not imply identical clock or pending-input state.
The optional `NativeStreetCheckpointCapture.publishing` factory accepts one
game-owned publication handle. While it is pending, the host admits no second
capture and waits for its terminal outcome during normal close or Quit without
cancelling it. The game retains its writer and separate scheduler, which must
complete off the main actor; failure permits shutdown but is not a saved game.
This waits for the publication outcome, not retirement of the game's scheduler.
This does not guarantee forced termination or stalled-storage recovery.
The game still owns its objective, streamed state, animation and durable save
policy. Restart creates a fresh street simulation. The engine-owned generated
courier can opt in with `--play-resume`; that bounded example restores its own
regional state but does not establish an independent game or general interactive
save. See #146 and #90.

The [interaction lab](../development/interaction-lab.md) maps window and
controller events to game actions. It pauses the clock on focus loss, advances
Jolt and commits bounded [entity changes](../../Sources/Core/EntitySimulation.swift)
before presenting the resulting snapshot. The store owns transform, cell and
activation data. It has no general archetype queries or persistent identities.
A streaming consumer keeps the old generation visible until replacement
admission succeeds. When the shared queue is full, resubmit the desired
window on later ticks while `usage.deferredCount` is nonzero. See
[ADR 0167](../adr/0167-deferred-sector-queue-admission.md).

The windowless interaction check also streams stationary meshes into a local
physics frame. See [ADR 0169](../adr/0169-physics-admission-scheduling-and-streaming.md)
for scratch admission, optional workers and collision replacement.

## Session and scheduler diagnostics

The native street host closes frame and job admission on window close or normal
Quit. Quit waits for submitted frames and previously stopped sessions before
replying to AppKit; a common-mode run-loop timer keeps retirement progressing
inside a nested event loop and reports prolonged waits. It retains owners while
work remains. Replay capture keeps its separate interruption and closeout path.
The windowless lifecycle tests exercise these transitions; visible Quit and an
independently pinned consumer remain open under [#206](https://github.com/mehul0810/aegis-engine/issues/206).

Run `AEGIS_TEST_WARMED_LIFECYCLE=1 swift test --filter testWarmedGenericHostSessionRetirementAndResize`
for four warmups and 32 measured windowless sessions. Each session submits
a job, renders at two extents and closes admission with a gated frame in
flight. The check waits for the host ticket and verifies renderer release,
drained jobs and zero target reservations before the next session.
Window activation, input, presentation and physical close/reopen remain separate.

Set `measuresExecutionTime` on the job configuration before creating the
runtime to include elapsed operation time in job metrics. It defaults to
false. Dispatched operations include async suspension and cancellation
checks. Completion callbacks, queued cancellations and dependency failures
that prevent dispatch contribute no execution time. Counts and durations
saturate. Use `AEGIS_JOB_TIMING=1 python3 Benchmarks/CPU/job-backlog.py`
to exercise the same workload with timing enabled. Job durations overlap
and cannot be added to infer frame time.

## Experimental scene-source gate

The v1 [`SceneDocument`](../../Sources/Core/SceneDocument.swift) is a data-only JSON loader for static camera and instance state. It turns validated values into the existing Core snapshot and keeps mesh IDs game-owned. The experimental [`SceneMeshAssetCatalog`](../../Sources/Assets/SceneMeshAssetCatalog.swift) resolves only referenced local packs under per-pack and aggregate source-byte budgets, and caps the retained logical mesh payload at a configurable limit (128 MiB by default). `SceneMesh.logicalByteCount` covers element strides and decoded texture bytes; it excludes allocator overhead, temporary decoder memory and GPU resources. The budget is checked after each bounded pack is decoded, so it does not cap peak decoding memory. The [candidate consumer](../../Examples/SceneDocumentConsumer/README.md) loads a mesh, adapts it to `SceneRenderMesh`, submits it through `SceneSnapshotRenderer`, and checks same-frame readback on a Metal-capable host. A 320×180 triangle readback passed on one M1 Max. Physical memory accounting, GPU asset residency, repeated lifecycle measurements, representative material work, and graphics-quality acceptance remain separate gates.

## Streamed generation activation

[`WorldSectorStream`](../../Sources/Core/WorldSectorStream.swift) can admit a complete [`WorldSectorGeneration`](../../Sources/Core/WorldSectorGeneration.swift) alongside its predecessor. The package-only `WorldSectorActivation` owner selects one generation and local frame at each tick. Keep both requests in the window until the replacement becomes visible. Give the same snapshot to rendering, collision and navigation. Call `SceneSnapshotFrame.retainSector` before submission so eviction cannot release the previous snapshot while its frame is in flight. Window byte counts exclude references retained by frames.

The [Core tests](../../Tests/Unit/WorldSectorGenerationTests.swift) cover stale requests, mixed revisions and retries. The [offscreen observer fixture](../../Tests/Rendering/SceneSnapshotRendererTests.swift) checks a paused load and a rejected four-metre rebase after admission. The next tick permits that same rebase while the previous frame waits on a Metal event. Compare the image sample, Jolt sweep and tile route, then check retirement after completion. The [native streaming session](../../Sources/Platform/NativeStreetScene.swift) accepts a prepared sector only after mesh admission. Its [native regression](../../Tests/Rendering/NativeStreetMeshStreamTests.swift) uses the same frame reducer with an offscreen Metal target, Jolt sweep and route query.

The [streamed sample](../../Samples/NativeWindow/SectorRoute.swift) derives a local collision interval and an eight-cell reference tile from its fixed lane at sector entry. [AsyncSectorRouteLoads](../../Samples/NativeWindow/AsyncSectorRouteLoads.swift) still loads one immutable mesh per sector. [Issue #11](https://github.com/mehul0810/aegis-engine/issues/11) remains open for authored multi-generation inputs, connected cross-sector navigation, visible traversal and physical residency and hitch measurements.

## Proposed memory allocations, not measurements

| Category | Proposed MB |
| --- | ---: |
| Resident textures | 1,100 |
| Geometry and world assets | 700 |
| Render targets and GPU working set | 600 |
| Animation, physics and navigation | 450 |
| Gameplay and ECS state | 250 |
| Audio | 150 |
| Streaming and decompression | 350 |
| Runtime and UI | 300 |
| Reserve | 600 |
| **Total** | **4,500** |

Treat these earlier initial envelopes as hypotheses to revisit on the new target, not reserved allocations or a guaranteed process footprint. The 32 GB is shared system memory, not an exclusive GPU budget. Compare process physical footprint, Metal allocation telemetry and system memory pressure together.

[ADR 0170](../adr/0170-physics-gameplay-and-reserves.md) covers post-step
contacts, controllers, ragdolls, optional collision detail and scratch recovery.

[ADR 0173](../adr/0173-open-world-production-primitives.md) records the
research, bounded interaction primitives and remaining production gates.

[ADR 0174](../adr/0174-material-normal-and-probe-rotation.md) describes
scaled street normals and opt-in diffuse probe rotation.
