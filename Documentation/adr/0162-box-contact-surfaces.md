# ADR 0162: Bound box contact surface properties

## Status

Experimental. This extends the existing Jolt box bridge and does not qualify
the physics subsystem for production.

## Context

All dynamic boxes already use Jolt linear-cast motion quality, and the bridge
had one fixed friction and restitution pair. Games need different reactions
for surfaces without modifying Jolt or exposing Jolt types through Swift. The
existing default behavior must remain available to current consumers.

## Decision

Accept finite friction and restitution values in the closed interval 0 through
1 per box. Defaults remain friction 0.2 and restitution 0. The bridge checks
these limits independently before creating a shape or consuming body capacity.
The old C function is retained with the same defaults. Jolt combines friction
using the geometric mean and restitution using the larger value. Query-only
bodies remain sensors and do not apply contact forces.

Preserve linear casting as the existing default for dynamic boxes. Static and
kinematic boxes keep their existing motion rules. Clone copies Jolt body
creation settings and simulation state, so the surface properties follow each
body. Retiring a box removes its Jolt body and rejects its old Swift handle.

## Consequences and validation

Synthetic tests compare friction-dependent sliding and restitution-dependent
fast impacts, check clone parity and removal, and reject malformed material
values without consuming capacity. The continuous collision test is a bounded
single moving box against a stationary wall, not a guarantee against tunneling
for every shape, angular motion, speed, density or time step. Representative
contact workloads, material calibration, game integration, resource exhaustion
and physical qualification remain open. The properties add no new per-frame
allocations in the wrapper; solver cost has not been benchmarked for varying
surface mixes.
