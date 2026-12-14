# ADR 0185: Keep rigid dual-quaternion skinning opt-in

## Status

Bounded implementation for #14. The default skinning mode remains linear.

## Decision

Use `StreetMeshSkin.Deformation.rigidDualQuaternion` only with unit scale
in both bind and current transforms. Validate the pose in the native session
and again before acquiring a deformation slot. Each palette entry stores
a rotation and its dual part in the first two columns of the existing
matrix allocation. Keep the original slot count, memory budget and
submission lifetime.

The Metal kernel chooses the largest-weight influence as its sign reference.
It reverses both quaternion parts for opposing signs and normalizes the sum.
The nonnegative projection onto the reference bounds the real-part length
below by the largest weight. The rotation carries the normal and tangent,
leaving handedness unchanged. The dual part supplies translation.

## Consequences

This mode counters collapse on axial twist. It can bulge around bends.
It does not implement scale, anatomical muscle shapes or authored
correctives. For scaled rigs use the ordinary linear path. An invalid
replacement leaves the last accepted native frame available.

The [diagnostic lab](../development/skinned-mesh.md#diagnostic-locomotion)
runs with `--volume` on either entry point. The offscreen path compares a
double-precision CPU calculation against Metal and checks normals and
tangents. A separate two-joint test checks unit radius at a 120-degree
twist, hemisphere correction, invalid scale and slot reuse. This checks
a local radius, without making a global volume or character-quality claim.
