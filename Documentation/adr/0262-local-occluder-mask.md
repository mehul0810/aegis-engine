# ADR 0262: Index enabled local-light box proxies

## Context

The generic snapshot renderer tests up to 16 box proxies for every contributing
point or spot light, even when only a few boxes are enabled for local-light
occlusion. The Courtyard House uses two enabled floor slabs among its existing
sun and sky proxies; its measured 4K offscreen relative budget was missed.

## Decision

Store a mask of enabled boxes in the reserved fourth component of the first
box's upper-bound vector. A filtered list has at most 16 entries, so its mask
is exactly representable as a Float. Iterate set bits in ascending order in
the local-light shader. Keep the original box order, positions, validation,
view and layer filtering, list size, and other consumers unchanged. Bit 12
continues to identify a nonempty local-light mask. Version and pin the changed
private shader contract and its offline library together.

## Limits and validation

The optimization does not change the hard-shadow approximation, its self-shadow
bias, precision limits, or its lack of indirect and transparent visibility.
Test empty, first, last, full and mixed masks; filtering; invalid visible and
filtered boxes; recovery; and sky and glass with local flags. Compare exact
matched house images and measure the same offscreen workload before and after.
A passing diagnostic is not interactive presentation, production visual
acceptance or hardware qualification.

A local M1 Max run on macOS 27.0.1 compared the same house view at
3840×2160, with five warmups and 30 alternating samples per mode. GPU p95
including readback was 11.50 ms off and 14.46 ms on at baseline revision
`64f12c1943c1c087031ec5e093b3330463c38eaf`, and 11.26 ms off and 12.10 ms on
with the mask. The latter met the predeclared 33.34 ms absolute and 20%
relative diagnostic limits in this run. All 29 saved PNGs matched byte-for-byte.
The shader source SHA-256 was
`4140f9b442ab2a9512829c8d272dea209ee511c2cc944f6287989eba9c098e65` and the
measured release executable SHA-256 was
`82ad66723951ee4cdc64ebc52ba8460ebdc288dc9b3621e7beede4892c99ca4e`.
This single offscreen comparison includes readback and is not a three-run
physical capture or evidence of presented 4K performance. The house option
remains off by default pending visual acceptance and representative profiling.
