# Runtime foundations

Build narrow components around the same first authored route. Do not start a general framework that has no consumer. The items below are implementation targets rather than claims about the current lab.

| Area | Deliverables | Acceptance |
| --- | --- | --- |
| Core | A configurable bounded [`FixedStepClock`](../../Sources/Core/FixedStepClock.swift) is integrated with the street simulation. The shared [RuntimeSession](../../Sources/Core/RuntimeSession.swift) owns the native lab driver and supports startup, teardown and retry. A separate experimental EngineRuntime validates fixed-step configuration and bounds registered references. Still needed: subsystem dependency ordering, validated engine configuration; structured errors; bounded typed events; resource ownership; native capability and version contracts. | The clock reports invalid elapsed input and time dropped by configured limits. Native factory tests cover repeated setup, frame readback and release. A bounded native submission tracker closes admission on stop while committed commands complete. Full runtime acceptance still requires a native window shutdown check with overlapping frames, subsystem ordering and process footprint checks. |
| Memory | The generic scene target generations can share a current/peak heap budget. Track physical footprint and Metal allocations without double-counting unified memory; then assess arenas, pools, alignment, heaps, staging, residency and pressure recovery where measured. | Profile the same scene on M1 Max with 32 GB unified memory, record allocation and pressure levels, stress budget limits, and repeat lifecycle leak checks. |
| Jobs | Hardware-aware worker budgets, dependency ordering, cancellation, bounded queues, latency instrumentation, QoS and explicit synchronization. Evaluate work stealing only if measured. | No unbounded queues or leaked work; compare queue latency and throughput under load. Do not assume direct control of performance-core placement. |
| ECS | Generational handles, archetype/SoA chunks, cached queries, deferred structural changes, declared access, versioned serialization and active/dormant/streamed-out states. | Reject stale handles; prove safe destruction, deterministic transitions and no avoidable steady-state allocations. Test 10k registered, 100k synthetic and 1m dormant/mixed long-term; active counts are separate. |
| World streaming | The game supplies the desired set to a synchronous, budgeted `WorldSectorWindow` in Core. Total world extent and coordinate range are game-defined; the engine must not impose a global map-area or world-coordinate maximum. Keep the current bundled storefront route working while introducing deterministic multi-segment synthetic fixtures. | Validate a 500 m synthetic route as one test fixture, then a larger multi-segment fixture without treating either size as a ceiling. Exercise connected navigation/collision, load/unload boundaries, continuity and a visible native route. Compare increasing total world extents while holding the active streaming window fixed; resident memory and per-frame work should follow explicit game-selected budgets, not total map size. Preserve local caps on each file, asset, sector, decompression, active entity/work set and allocation. The current `StreetPack` is lab-only: 32 KiB, at most 64 buildings and 8 interiors, a 256 m footprint, and ±1,024 m coordinates. It is not the general world API and those bounds must not be promoted to engine-wide world limits. |
| Skeletal animation | Provide a generic consumer hook for an original game-supplied rigged player, without engine-owned or private game assets. Core now validates skeleton identity, joint order, transforms, and bounded skin influences and evaluates bind-relative palettes. GPU deformation, pose update ownership, and reset still need runtime integration. | Use a public synthetic rig and a non-box test actor. Validate malformed rigs and weight bounds, animated silhouette and motion in the renderer, camera/collision separation, lifecycle reset, and a visible native small-route run. Until then the box player is a lab placeholder and no rigged-player API is considered available. |
| Math | SIMD vectors/matrices, transforms, quaternions, bounds, ray tests, interpolation and conversions as needed. A bounded `WorldPosition` foundation now stores finite absolute metres in Double precision and converts relative to a nearby origin into caller-budgeted Float coordinates. | Check conventions, precision loss and invalid/boundary inputs. The sector window uses game-defined origins to verify local placement. The generic scene uses per-view origins; validate simulation, asset placement and renderer continuity across sector boundaries. |

## Experimental scene-source gate

The v1 [`SceneDocument`](../../Sources/Core/SceneDocument.swift) is a data-only JSON loader for static camera and instance state. It turns validated values into the existing Core snapshot and keeps mesh IDs game-owned. The experimental [`SceneMeshAssetCatalog`](../../Sources/Assets/SceneMeshAssetCatalog.swift) resolves only referenced local packs under per-pack and aggregate source-byte budgets, and caps the retained logical mesh payload at a configurable limit (128 MiB by default). `SceneMesh.logicalByteCount` covers element strides and decoded texture bytes; it excludes allocator overhead, temporary decoder memory and GPU resources. The budget is checked after each bounded pack is decoded, so it does not cap peak decoding memory. The [candidate consumer](../../Examples/SceneDocumentConsumer/README.md) loads a mesh, adapts it to `SceneRenderMesh`, submits it through `SceneSnapshotRenderer`, and checks same-frame readback on a Metal-capable host. A 320×180 triangle readback passed on one M1 Max. Physical memory accounting, GPU asset residency, repeated lifecycle measurements, representative material work, and graphics-quality acceptance remain separate gates.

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
