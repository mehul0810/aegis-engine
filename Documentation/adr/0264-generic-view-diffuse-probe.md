# ADR 0264: Supply diffuse environment probes to generic scene views

## Context

The generic snapshot PBR path can use an analytic two-colour sky and a small
set of authored bounce panels. The reusable `StreetDiffuseEnvironmentProbe`
already reduces a bounded linear HDR environment to cosine-convolved L2
spherical harmonics, but only the street renderer can consume it. Independent
games cannot send the same probe through `RenderSceneSnapshot`'s generic PBR
path.

## Decision

Add a renderer-neutral `SceneDiffuseIrradianceProbe` value in `AegisCore` with
nine real-SH `SIMD4<Float>` coefficients in the existing +Y-up basis, ordered
`[Y00, Y1-1, Y10, Y11, Y2-2, Y2-1, Y20, Y21, Y22]`. Accept
only nine finite coefficients, a zero reserved lane, and absolute coefficient
magnitudes no greater than 256. The payload is exactly 144 logical bytes.
Linear interpolation preserves both endpoints and rejects nonfinite or
out-of-range weights. The existing street probe exposes a lossless conversion
to this value without transferring or retaining its source image.

Each `SceneRenderView` can optionally carry one probe. The game selects a
connected lighting region for each view; callers can interpolate samples
before building a snapshot. `DiffuseIrradianceVolume` can supply the sample
through `SceneRenderView.withDiffuseIrradianceProbe(from:at:)`; the caller
chooses the receiver point and handles a nil result outside the volume. This
copies a bounded sample into the view and leaves the source view unchanged.
Two volumes can be sampled and blended through
`withBlendedDiffuseIrradianceProbe(from:to:at:weight:)`. Endpoint weights use
only the selected volume, while interior weights require both volumes to
contain the receiver; a missing sample returns `nil` so the caller can keep
its last accepted view. Volume selection and region connectivity remain the
consumer's responsibility.
The generic PBR shader evaluates the nine-term
diffuse response per fragment. It replaces the analytic sky's diffuse term
while preserving that path's current glossy sky approximation. With no sky,
the probe replaces the legacy 3% ambient fallback. A pure metal receives no
Lambertian probe energy. The optional probe is packed after the existing
per-view environment fields and is counted against the snapshot's logical
payload budget. The maximum packed fragment payload is 3,152 bytes.

ABI 19 adds data after the existing environment rows. Consumers that require a
precompiled ABI 18 `SceneSnapshot.metallib` must rebuild and update the reviewed
artifact pin before using this engine revision; the loader continues to reject
stale or mismatched artifacts.

## Frozen functional checks

Before the GPU readback comparison, freeze the fixture at a 17 by 17
RGBA16Float center receiver, with a gray 0.5 base, zero direct-light energy,
one selected view and the same camera for the enabled and disabled snapshots.
The constant-plus-directional probe response must match the independent CPU
SH evaluation after dielectric Fresnel within 0.004 absolute per linear RGB
channel. The no-probe image must repeat exactly after an enabled draw; a pure
metal's probe-only result must stay below 0.01 RGB vector magnitude. Core
checks reject malformed counts, nonfinite values, nonzero reserved lanes,
oversized coefficients, invalid normals and invalid blend weights. Snapshot
accounting must add exactly 144 bytes and reject a budget one byte below the
required payload.

## Evidence and limits

The focused Metal readback passed on the available Apple GPU, including a
probe after optional skylight rows and a nonzero blocker offset. All 11 Metal
shader sources compiled. Two independent ABI 19 package builds produced
byte-identical `SceneSnapshot.metallib` and sidecar files; the library SHA-256
is `a539e5ccde46d0adc50bc7ab1e586646c79c5b08f87a1831b5e7285841f17841`.
The matching shader-source SHA-256 is
`903f98c9e7005d7348ba40b69dc5ddffa4b997e311fe672d8c56057fa55c6af5`.
Reproduction commands are `swift test -j 2 --filter
SceneEnvironmentTests/testGenericPBRUsesPerViewDiffuseProbeAndKeepsNoProbeFallback`,
`python3 Scripts/compile-metal-shaders.py`, and
`python3 Scripts/test-snapshot-metallib.py`. The latter rebuilds the ABI 19
library in a relocated temporary checkout and checks the bytes against the
loader pin; no generated metallib is retained in the repository.

The earlier street-only probe decision remains in [ADR 0021](0021-diffuse-image-probe.md).
The [render capability audit](../architecture/render-capability-audit.md) and
[17 December functional qualification](../development/functional-qualification-2026-12-17.md)
retain the broader limitations and prior qualification context; this adapter
does not replace or widen that evidence.

This is an opt-in diffuse environment fill, not visibility-aware global
illumination. A view has one uniform probe, so a view spanning a wall or
separate lighting regions can leak light; games must select an appropriate
region or use separate views. This path adds no scene capture or bake, local
visibility, dynamic multi-bounce transport, probe blending within the
shader, or specular image lighting. It does not validate the Courtyard House,
an independent consumer, physical display quality, Level 3, Level 4, or 4K.
The existing capability maturity remains unchanged.
