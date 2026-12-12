# ADR 0160: Keep temporal weather exposure per camera

## Status

Experimental.

## Decision

`SceneAtmosphereExposure` is caller-owned state for one view. The caller supplies an environment sample, outdoor exposure, daylight, enclosure state, elapsed simulation time and camera-cut signal. Exposure moves exponentially toward the local target. Enclosure forces local rain to zero immediately while retained surface wetness dries at the caller-configured rate. Wetting and drying use a bounded closed-form update with constant inputs over each interval. The first sample and cuts reset history to the supplied environment and local exposure. Invalid inputs leave state unchanged.

## Limits

This is a homogeneous approximation. The caller owns roof and shelter detection, per-view state, discontinuities and input sampling. State subdivision produces matching results only for constant input over the interval, within floating-point rounding. The helper does not simulate raindrops, water transport, material drying or spatial volumes. It does not establish GPU cost, perceptual quality or production qualification.
