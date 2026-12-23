# ADR 0261: Opt-in box visibility for local snapshot lights

## Context

Direct point and spot lights in the generic snapshot renderer can illuminate
surfaces through opaque walls. Existing authored sunlight proxies and their
legacy output must remain compatible.

## Decision

Allow an author to opt an existing opaque `SceneSunBlocker` box into local
point and spot visibility. Test the finite receiver-to-emitter segment in the
legacy and PBR snapshot paths. Reuse the existing per-view and per-render
layer filters and the existing maximum of 16 boxes and 32 selected lights.
The previous initializer leaves this behavior disabled. The shader ABI and
source and library pins change together.

## Limits

This is a hard, box-proxy approximation. Receivers inside a box and entries
within a nominal one-millimetre receiver bias do not shadow; grazing contacts
are ignored. These choices can leak light near walls. The calculation uses
local Float coordinates, so precision degrades at large local offsets. It
does not provide soft shadows, transparent transmission, visibility for
indirect bounce, or shadowing from unrepresented geometry. It also gates the
local-light contribution to the approximate reflection-panel highlight; it
is not an area-light visibility solver.

## Validation scope

The environment suite compares point and spot controls, both material paths,
large world origins with small local coordinates, segment and mask cases,
and default-off compatibility. The optional environment benchmark measures
32 lights and 16 non-intersecting boxes at 320 by 180 in an offscreen buffer.
These checks do not establish presentation, production visual quality or 4K
performance, and the feature remains opt-in.

On an Apple M1 Max, a local 30-sample run after five warmups measured GPU
p95 of 0.283 ms with the flag off and 1.835 ms with it on for that synthetic
workload. The target allocation was 507,904 bytes and renderer logical
resources were 17,088 bytes; this is not a complete process or GPU memory
measurement. The experiment's enabled p95 ceiling was 33.34 ms. This single
run is not a hardware qualification or a 4K performance estimate.
