# ADR 0079: Derive contact visibility from opaque depth

## Context

The forward renderer needs local indirect shading under furniture and characters even when there is little direct sunlight. The main draw has distinct diffuse ambient and direct light terms. A small opaque depth view can supply contact visibility before that draw.

## Decision

Provide `ScreenSpaceContactOcclusionPass` in AegisMetal. The caller supplies matching, single-sample Depth32Float and RG16Float targets and the scales and clipping distances of a symmetric, non-reversed perspective camera. The command retains resources and orders the depth, visibility and lighting passes. Limit the capture to 1,048,576 pixels and 2,048 pixels on either axis. The caller chooses a lower resolution and an appropriate radius for its scene.

Reconstruct view distance and surface orientation from depth. Evaluate sixteen nearby points in eight directions, retain the strongest contribution in each direction, and fade the result in view distance. Red carries ambient visibility. Green carries linear view distance and zero marks background or distant geometry. A forward consumer can use the green channel to reject unrelated pixels when upsampling and multiply only its indirect diffuse light by the red channel.

The approach uses view-space reconstruction described by [McGuire, Mara and Luebke](https://research.nvidia.com/sites/default/files/pubs/2012-06_Scalable-Ambient-Obscurance/McGuire12SAO.pdf). This pass uses its own small fixed kernel. Only opaque geometry visible in the depth view contributes. Thin geometry, limited screen coverage and depth discontinuities can leave gaps or approximate contacts.

## Validation

The Metal readback tests a flat surface, nearer opaque geometry, a local contact, background and invalid target dimensions. A game integration must still compare contact, edge behavior and performance on a representative moving route.
