# ADR 0086: Evaluate a bounded Jolt integration

## Status

Experimental. The local ARM64 implementation has a bounded virtual capsule
controller with targeted regression coverage. Resource exhaustion, lifecycle,
game animation integration, route behavior and production performance remain
unverified.

## Context

AEGIS provides planar motion arithmetic but no rigid-body solver. Monsoon owns
its controller and static collision rules. A physical box that is pushed by a
character and struck by a car needs shared contact simulation without changing
the game session's value-copy semantics.

## Evaluation

The candidate pins Untold Engine's SwiftPM fork of Jolt 5.6.0 at commit
`31563d34c249147beadee0eb61994dc3b65b57bf`. Comparison against upstream
5.6.0 found only its SwiftPM manifest and ignore entries differ. Jolt uses
the MIT license. The Jolt library and the bridge must use matching feature
defines in debug and release configurations.

A local ARM64 SwiftPM consumer ran Jolt's falling-body example. An initial
bridge offers bounded box worlds, static and dynamic bodies, kinematic targets,
linear casts and a bounded snapshot used to clone worlds with remapped handles.
These APIs are experimental and are not a complete character or vehicle
controller. The game remains responsible for its existing collisions.

The bridge now also exposes Jolt `CharacterVirtual` through a Swift capsule
controller. It accepts feet-based positions, bounded capsule dimensions, a
world-Y gravity field, heading, horizontal velocity relative to the support
surface and a one-step jump request. Supported motion carries the full ground
velocity and gravity; jumps apply only on walkable ground. Each world supports
at most 16 controllers; movement steps are limited to 50 ms, collision
iterations and hit collection are capped, and ground states have stable
engine-owned values. Box transforms accept bounded unit-quaternion orientation.
Characters cannot be cloned; the body-only clone operation rejects worlds that
contain one. Local tests on Apple Silicon cover standing on a floor, walking,
turning, stepping, moving-platform velocity, steep-slope climb/jump rejection,
jumping, landing after a long fall, invalid input, handle ownership, removal,
capacity and the clone restriction. This is controller behavior evidence only,
not integration with a rendered rig or a game route.

## Open issues and acceptance

Jolt's fixed scratch allocator aborts the process on exhaustion. A 256-body
stress workload measured roughly 1.21 MB of temporary allocations, but this
does not establish a safe upper bound for every allowed world. Dense contacts
also produced a reported update error. Establish and enforce resource bounds
and test failed steps before shipping. The C bridge requires callers to
synchronize world destruction with all other calls. Process-global Jolt
factory ownership and coexistence with other integrations require a defined
contract.

A clone test preserved contacts for the tested topology, but world copying
duplicates memory and needs performance measurement. Prove body topology,
capacity, stale handles, copy isolation and failed-restore behavior. Integrate
the capsule controller with a game-owned rig and animation state, then measure
the same route and active/sleeping body workloads on physical Apple Silicon.
Wheel traction, suspension, large-world transitions, allocator exhaustion
recovery and production validation remain future work.
