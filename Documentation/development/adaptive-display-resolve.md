# Opt-in adaptive SDR/EDR display resolve (#73)

AdaptiveDisplayResolve reuses the existing ToneMapPass display curve
and caches at most one SDR and one optional extended-linear pipeline.
The default renderer and PBR/SDR resolve are unchanged. A pipeline
failure leaves a valid SDR-only object; headroom updates do not compile
new pipelines or reset the caller's exposure adaptation.

Scene input remains scene-linear Rec.709 in RGBA16Float. SDR output
is the encoded BGRA8Unorm_sRGB attachment; extended output is linear
RGBA16Float in the caller's extended-linear sRGB color space (same
primaries as Rec.709). A current headroom sample is relative to SDR
white; bounds remain 1–8 and round downward at FP16 precision.
Sub-quantum extension selects SDR rather than claiming HDR format.

The owner supplies a fresh display generation, layer confirmation and
available headroom. NativeDisplayObservation can read the actual
NSScreen current maximum component and CAMetalLayer format/color space/
EDR flag on the main actor. It does not set preferences, create a
window or configure the layer. The owner must opt in and configure an
appropriate extended-linear layer, then confirm with a fresh sample.
A missing screen, mismatched layer, unavailable pipeline/headroom or
insufficient attachment bytes selects SDR. If SDR does not fit the
logical output-byte grant, no plan is issued. This does not reserve
residency; existing resource owners still budget actual drawable memory.

Prepare output for the chosen plan. Recheck its generation, format,
rounded headroom and byte grant against a fresh observation immediately
before encoding. A stale plan, wrong drawable configuration or invalid
same-queue retaining command is refused; do not reinterpret an old
EDR target as SDR. Acquire the newly selected target on another frame
and preserve caller exposure. Existing distinct extended attachment
constraints still apply. Present only to the matching actual color
space and do not claim a display calibration from shader readback.

Primary platform API references:
- https://developer.apple.com/documentation/appkit/nsscreen/maximumextendeddynamicrangecolorcomponentvalue
- https://developer.apple.com/documentation/quartzcore/cametallayer/wantsextendeddynamicrangecontent
- https://developer.apple.com/documentation/quartzcore/cametallayer/colorspace

Regression source covers invalid/quantized headroom, missing observation,
budget and explicit SDR fallback, cached varying-headroom resolve,
stale plans and numeric gray/highlight readback. Tests/builds were not
run. The independent native window/layer integration, physical SDR/EDR
calibration and output transitions, representative scene skin/highlight
inspection and callback/resolve/residency timing remain open under #73.
No maturity promotion.
