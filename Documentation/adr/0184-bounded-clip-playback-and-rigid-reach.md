# ADR 0184: Bound interrupted clip playback and fit rigid two-segment chains

## Status

Local experiment for #14 and #80. The existing arm fixture, asset format,
renderer defaults and capability levels stay unchanged.

## Decision

Keep one sampled destination and at most one frozen source pose per player.
On interruption, freeze the pose the caller last received. Blend local
transforms with smoothstep over a caller-selected duration. A zero-duration
request cuts immediately and clears the transition. Invalid requests return
false without consuming time. Check aggregate clip and key limits and the
ordered bind layout before admitting a set. The existing skeleton joint
limit bounds per-pose work. No transition history grows with interruptions.

Fit two immediate ancestors of a tip in skeleton space using the existing
two-bone solver. Convert the result back to local rotations, optionally
preserving a requested absolute tip orientation. Reject scaled ancestry.
The caller chooses contact timing, support surfaces, bend directions,
controller travel, lighting and clip policy. The native rig lab owns the
example walk, turn, curb and reach.

## Consequences

An interrupted fade preserves pose continuity. It can still change velocity.
The solver evaluates global matrices for each chain. The lab applies legs
and the optional arm serially on one small rig. Its readback probe uses a
second deformation buffer set outside the interactive path. Timings from
the serial replay exclude window presentation and cannot establish crowd
capacity. See the [rig lab checks](../development/skinned-mesh.md#diagnostic-locomotion)
for commands and limits.
