# ADR 0056: Add an opt-in PBR Neutral resolve with manual exposure

## Decision

Keep direct SDR and the existing Reinhard resolve as defaults for their
current callers. Add an opt-in PBR Neutral resolve with a finite manual
exposure adjustment from −8 to +8 stops. Zero uses authored scene radiance.
Each stop multiplies linear input by two before the tone curve. The range
bounds the diagnostic control and is independent of scene lighting units.

The pass expects linear Rec.709 in RGBA16Float and outputs to the usual
BGRA8 sRGB target. The shader writes linear SDR and the render target
applies the sRGB transfer function once. Negative and nonfinite source
channels are replaced with zero before exposure. The neutral library
uses strict floating-point behavior. The existing shader and its compiler
settings are retained for old callers.

The implementation follows the published equations. It adds no shader
source dependency. [Khronos PBR Neutral specification](https://github.com/KhronosGroup/ToneMapping/blob/main/PBR_Neutral/README.md#pbr-neutral-specification).

## Verification and scope

Use `aegis-demo --pbr-neutral STOPS` to select the path in the native lab.
An independent scalar reference verifies dark, midtone, saturated,
highlight and invalid inputs in the physical Metal tests. Native resolve
parity is checked against the same public pass. The benchmark
`aegis-benchmark --pbr-neutral-check` compares both operators on a fixed
HDR scene at 720p and 4K offscreen.

Automatic exposure, game-level lighting calibration, HDR display output,
wide-gamut transforms and production visual acceptance remain open.
