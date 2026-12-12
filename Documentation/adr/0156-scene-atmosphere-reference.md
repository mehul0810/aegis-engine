# ADR 0156: Add a bounded scene atmosphere reference

## Status

Experimental.

## Decision

A game may derive a homogeneous scene atmosphere from an `EnvironmentState` and authored clear and storm endpoints. Rain blends the endpoints. The game supplies daylight and outdoor exposure fractions, so it retains control of solar lighting and shelter. Wetness follows the independent weather wetness signal and exposure. Linear RGB, extinction and wetness are bounded. The neutral setting has zero extinction and wetness. The CPU reference applies Beer–Lambert transmission over a finite nonnegative distance in metres.

## Limits

The generic snapshot renderer uses this reference for distance haze and an experimental wet material response as described in [ADR 0157](0157-snapshot-environment.md). Spatial volumes, precipitation, atmospheric scattering and sky rendering are outside the model. Visual quality and hardware qualification remain open. The scene owner must provide consistent daylight and exposure inputs for its environment and interiors.
