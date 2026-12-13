# ADR 0173: Add bounded open-world interaction primitives

## Status

Experimental. Research and implementation toward #13, #74, #76, #87 and
#88. These additions do not establish a production-ready engine or game.

## Research and assessment

Physically based material inputs need consistent color and roughness values
across lighting environments. AEGIS has metallic-roughness inputs, but indirect
light, scene reflections, dynamic shadows, representative art and temporal
quality remain open. See [Epic's material guidance](https://dev.epicgames.com/documentation/en-us/unreal-engine/physically-based-materials-in-unreal-engine).
The opt-in sun halo here is an authored approximation. It is not a physical
atmosphere or a complete sky in the native interactive host.

World cells need bounded active work, continuity across load transitions and
representations of distant content. See [World Partition HLOD](https://dev.epicgames.com/documentation/unreal-engine/world-partition-hierarchical-level-of-detail-in-unreal-engine).
AEGIS has sector streams and budgets, but independent consumer routes, durable
state, distant proxies and seam recovery remain qualification work.

Vehicle forces and collision handling must be validated together. Jolt's
[vehicle constraint documentation](https://jrouwe.github.io/JoltPhysics/class_vehicle_constraint.html)
notes solver tradeoffs when vehicles interact with light objects. The new
optional aerodynamic load is not a Jolt vehicle constraint and does not add
wheel reactions against dynamic ground.

A saved world requires consumer-defined persistent data and recovery. See
[Epic's save system documentation](https://dev.epicgames.com/documentation/en-us/unreal-engine/saving-and-loading-your-game-in-unreal-engine).
An in-memory ledger is only a part of that contract. Production saves need
versioning, durable atomic writes, recovery and consumer validation.

## Decisions

GameBalanceLedger uses integer units, bounded accounts, ordered atomic transfer
batches and optimistic revisions. The game supplies ownership, definitions,
prices, initial issuance, persistence, authorization and replay policy. The
ledger is single-owner, in-memory and does not handle real money.

ProjectileTrace advances one point trajectory over a fixed-step chord and
queries the closest eligible rigid body, optionally excluding one live body.
The caller owns ammunition, damage, animation, collision policy and effects.
Virtual characters are excluded from the underlying query. One point ray does
not represent projectile volume. A chord fraction approximates impact time
under acceleration. Dynamic scene updates must be serialized with queries.

VehicleAerodynamics applies a bounded wind-relative drag and downforce impulse
at a caller-selected point. The caller chooses coefficients, coordinates and
tick order. The impulse is an approximation and needs coupled vehicle handling
and vehicle-to-ground tests before use in production.

## Evidence and next gates

Run swift test, swift build -c release, shader compilation and the Metal sample
checks. These checks use synthetic scenes. For performance, [Apple's guidance](https://developer.apple.com/documentation/Metal/improving-your-games-graphics-performance-and-settings)
recommends recording the relevant GPU time and workload. An independently pinned
consumer must exercise representative art and gameplay on physical hardware,
including sustained frame-time tails, memory, streaming and recovery, before
production qualification. Preserve unsupported tiers as unverified.
