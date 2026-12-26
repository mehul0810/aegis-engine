# ADR 0276: Keep a posed limb clear of measured obstacles

## Context

Endpoint constraints can hold the hand in place while a forearm clips
the torso or clothing. Altering the rest pose or weights moves the
problem to another pose and can disturb authored grips. A triangle
sweep on every joint update would also involve the render meshes in
Core.

## Decision

Use an [opt-in fit](../../Sources/Core/SkeletalClearance.swift) for one
rigid subtree and a caller-selected axis. A sphere on the moving limb
describes a circle around the pivot. Each obstacle excludes at most one
arc on that circle. Split wrapped arcs and find the first gap within the
positive rotation budget. Keep the search bounded to two sets of at
most sixteen proxies and an arc of at most a quarter turn.

Check the initial pose with its existing joint limits. Compose offsets
without the common root translation so a distant origin cannot erase
a small penetration. Recheck the actual stored local rotations, limits
and surface gap before returning the candidate.

## Consequences

The caller chooses the proxies and prioritises intentional contacts.
A locked subtree can be tested with zero adjustment. An infeasible or
unrepresentable fit can be declined without publishing a partial pose.
This checks one pose and one direction. A different direction, elbow
adjustment or pose may work. The fit cannot guarantee clearance of
geometry outside the measured proxies or between samples. Follow
[the lab guide](../development/character-lab.md#keeping-a-free-arm-clear-of-clothing)
to validate a fit in motion.
