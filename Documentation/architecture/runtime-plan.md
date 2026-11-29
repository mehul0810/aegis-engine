# Runtime foundations

Build narrow components around the same first authored route. Do not start a general framework that has no consumer. The items below are implementation targets rather than claims about the current lab.

| Area | Deliverables | Acceptance |
| --- | --- | --- |
| Core | Explicit lifecycle and dependency ordering; validated configuration; structured errors; monotonic fixed ticks; bounded typed events; resource ownership; native capability and version contracts. | Repeatable init/shutdown, no cycles, leak checks; incompatible data and invalid inputs fail predictably. |
| Memory | Track physical footprint and Metal allocations without double-counting unified memory; then assess arenas, pools, alignment, heaps, staging, residency and pressure recovery where measured. | Profile the same scene on M1 Max with 32 GB unified memory, record allocation and pressure levels, stress budget limits, and repeat lifecycle leak checks. |
| Jobs | Hardware-aware worker budgets, dependency ordering, cancellation, bounded queues, latency instrumentation, QoS and explicit synchronization. Evaluate work stealing only if measured. | No unbounded queues or leaked work; compare queue latency and throughput under load. Do not assume direct control of performance-core placement. |
| ECS | Generational handles, archetype/SoA chunks, cached queries, deferred structural changes, declared access, versioned serialization and active/dormant/streamed-out states. | Reject stale handles; prove safe destruction, deterministic transitions and no avoidable steady-state allocations. Test 10k registered, 100k synthetic and 1m dormant/mixed long-term; active counts are separate. |
| Math | SIMD vectors/matrices, transforms, quaternions, bounds, ray tests, interpolation and conversions as needed. | Check alignment, conventions, precision loss and invalid/boundary inputs. Use hierarchical/double world coordinates where needed, float local GPU coordinates. |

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
