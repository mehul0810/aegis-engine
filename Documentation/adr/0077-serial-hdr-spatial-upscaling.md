# ADR 0077: Compare spatial reconstruction before the SDR resolve

## Context

The first native game needs to compare lower internal render resolutions against a full resolution reference using the same route. Existing temporal experiments require depth, history and motion validation. A spatial comparison needs only the current HDR frame.

## Decision

Add an opt-in `AegisMetal.HDRSpatialUpscalePass` for serial offscreen work. It creates a device-gated MetalFX spatial scaler in HDR mode and one private RGBA16Float output texture. The caller renders the input and encodes the upscale and the existing SDR tone map in order on the same retaining command. Input and output must have exactly matching aspect ratios. The output extent is capped at 4096 per dimension and its logical byte size must fit a caller budget before allocation. Driver padding, scaler scratch and other render targets are outside the byte estimate.

Reuse the output only after the prior command reaches a terminal state. If encoding is abandoned before submission, dispose of that pass and construct a new one. This keeps the output of a new pass independent of references still held by the old command. Make the required texture usage available to the caller. Unsupported configurations fail explicitly so a comparison cannot accidentally measure native rendering under a spatial label. Keep the native and temporal paths as independent controls. The serial pass is unsuitable for multiple frames in flight.

## Validation

The Metal regression checks extent and budget validation, output ownership across serial commands, and the preservation of values above SDR white. For a game comparison, replay the same simulation states and camera at both internal resolutions and resolve to the same output size. Assess timing and fixed images separately before choosing any display policy.

See [Apple's spatial scaler documentation](https://developer.apple.com/documentation/metalfx/mtlfxspatialscalerbase) for input, output and texture usage requirements.
