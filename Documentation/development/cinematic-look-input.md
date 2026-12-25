# Bounded cinematic look input

[#102](https://github.com/mehul0810/aegis-engine/issues/102) requests a
consumer-authored color grade and bloom while preserving the calibrated
exposure and display resolve. `AegisCore.CinematicLook` provides a bounded
scene-linear Rec.709 processor for CPU-authored radiance previews, generated
comparison images and stills. `AegisMetal.CinematicLookInput` prepares that
radiance as the same RGBA16Float source consumed by the existing Metal
`ToneMapPass`. It does not add a GPU readback or change any default rendering
route. It is not a real-time full-resolution bloom pass.

## Contract and existing resolve integration

A grade table has a uniform 2–33 sample cube, linear radiance domain from
1 to 64, and R-fastest/G/B indexing. Require exactly dimension cubed finite
RGB entries in that domain. Use trilinear interpolation in the cube, carry
radiance above the domain through as an unclipped per-channel residual, and
mix the grade with the original radiance at a game-owned strength in 0–1.
The result is constrained to finite, nonnegative FP16 radiance. At zero
effective strength the original color is retained without table sampling.

Bloom operates on the graded radiance. Its threshold uses Rec.709 exposed
luminance relative to reference white, with an excess-based extraction
continuous at that threshold. A normalized Gaussian kernel is separable
with radius 1–8 input pixels and edge-clamped sampling. Add the filtered
radiance with strength in 0–1, conserving the color of each extracted
sample rather than adding a white halo. The additive result is bounded
to finite FP16; this is an authored effect, not a measured optical model.

Meter the original radiance in the caller's existing exposure workflow.
Supply the same `ToneMapPass.Exposure` to preparation and the display pass:
exposure determines the threshold once, but the returned texture is
**unexposed**. The existing display pass applies exposure/roll-off and
authoritative display encoding once. For example, a game can prepare each
small reference/preview image and submit it to the same SDR display resolve:

```swift
guard let source = CinematicLookInput.prepare(device: device, look: look,
        pixels: linearRGB, width: width, height: height, exposure: exposure,
        amount: lookAmount, maximumAdditionalBytes: reservedBytes) else {
    // Keep the previous valid preview or use the ordinary neutral path.
    return false
}
return toneMap.encode(source: source, output: output, command: command,
                      exposureOverride: exposure)
```

Use a `.pbrNeutral(exposure:)` or display-target ToneMapPass when passing
an exposure override; the reference route only supports neutral exposure.
Provide a distinct same-size render target as required by ToneMapPass.
The caller still selects SDR or supported extended-linear output, owns
command completion and resource lifetimes, and composites UI after the
photographic resolve. Do not pre-apply display transfer or process the HUD.

Amount in 0–1 is a game-owned per-sample fade. Fade a preset smoothly to
neutral before swapping a LUT or bloom radius, then fade back in. Amount
zero bypasses both effects exactly for valid CPU input, and grade or bloom
may be disabled independently. Invalid bounds, image data or allocations
return nil without publishing a partial source. Keep the last accepted
settings and source, or the ordinary neutral route.

Images are bounded to 1,024 in either dimension and 262,144 pixels total.
Use a compact input array within that capacity; the LUT has at most 35,937
entries. The processor validates the logical scratch reservation before
allocating up to three pixel arrays. The adapter also reserves packed
RGBA16F upload bytes and logical texture bytes. These are logical bounds,
not an estimate of Metal's actual allocation or CPU wall time. Do not use
the CPU path for the production 4K frame loop.

## Evidence still required

Regression source covers authored table interpolation, neutral and phased
strength, out-of-domain highlight retention, normalized bounded bloom,
invalid data and budget refusals. A separate Metal test prepares a source
texture and sends it through the existing ToneMapPass/OffscreenFramePlan
route, comparing the resolved channels. Neither test suite or build was
run under the owner's waiver. No GPU shader was added.

An independent pinned consumer must still qualify a GPU implementation for
sustained game rendering; compare matched neutral/graded/bright-emitter
shots, reference patches, highlight roll-off and halo/transition budgets;
measure GPU tails, allocations, resizing and HDR/SDR output on physical
displays; keep UI untouched. No production maturity or new display claim
follows from this preview path.
