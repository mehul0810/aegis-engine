# ADR 0085: Bounded planar motion steps

## Context

Monsoon integrates character velocity and vehicle speed in its game controller. Shared
fixed-step arithmetic needs finite input handling while the game retains its own
terrain, pedestrian and vehicle collision rules.

## Decision

Expose independent, validated planar velocity and longitudinal vehicle steps in
AegisCore. The game supplies acceleration, braking, resistance, speed limits and
direction-change delay. Vehicle integration uses metres and seconds, clamps thrust
at the speed limit, and preserves residual overspeed until resistance slows it.
Character velocity approaches its target without overshoot. Both operations return
an optional result and leave caller-owned state untouched on invalid input.

## Tradeoffs and validation

This is a fixed-step approximation. It has no wheel contacts, traction, rigid-body
solver, impulse transfer, or continuous collision detection. Monsoon owns contact
resolution and animation. The calculations have constant work and allocate no
persistent state. Tests exercise braking, reversal, invalid input and numerical
boundaries. Validate game handling and frame costs on the target hardware before
selecting production defaults. Reconsider the interface when a measured, licensed
rigid-body integration supplies vehicle and character controllers.
