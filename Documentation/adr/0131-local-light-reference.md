# ADR 0131: Bounded local lights for generic views

Proposed for issue #31. The first implementation is a standalone AegisCore CPU reference.

A game submits up to 256 point or spot emitters with unique nonzero identifiers. Construction checks the count before sorting by ID. Each view scans this set once and selects every emitter sharing a visibility bit. Callers supply the active set and a per-view limit of 0–32. Excess matches and matching centres outside the view's local conversion budget reject the entire selection. There is no ranking or frustum test. The ceilings bound CPU work and storage and are provisional until measured in a renderer.

Light positions use absolute Double metres. Selection subtracts the view origin before narrowing to Float. The caller chooses an origin close enough to resolve the smallest separation of interest in that local frame. The maximum influence range of 4,096 metres applies to an emitter, independent of absolute world position.

Linear RGB channels range from 0 to 1. Peak intensity ranges from 0 to 64 in relative units. At distance d inside range r, the radial weight is (1 − d²/r²)² / (1 + d²), following the street shader's bounded radial profile. At and beyond r the weight is zero. A spot's outward axis uses world axes, and its outer and inner half-angle cosines satisfy 0 ≤ outer < inner ≤ 1. Angular weight follows smoothstep between the two cosines, reaching full strength inside the inner cone. Both emitter types return peak radiance at the centre. Samples use view-local coordinates and exclude material and shadow response.

Keeping the set alongside the snapshot lets a consumer exercise selection and shading numerics without changing frame payload accounting or the directional render path. After the shared renderer work lands, the next step is an opt-in bounded GPU submission with two-view CPU/GPU comparisons, including empty-list directional parity. Interior and street readbacks and CPU/GPU scaling remain issue acceptance gates.

## Metal integration (#31)

Run `AEGIS_MEASURE_LIGHTS=1 swift test -j 2 --filter 'StreetLocalLightTests|SceneEnvironmentTests|SceneLocalLightTests'`.
The street uses three original panels, linear RGBA16Float at 256²,
point and spot lights, and a four MiB target budget. Require identical
repeated pixels, increasing center red at 0, 1, 8 and 32 lights, rejection
at 33 and exact recovery. After five warmups compute p95 over 30 frames
without readback. CPU submission and GPU duration must each stay below
33.34 ms. Keep the two-view, mask, origin, radial and cone references.

After a release build run `.build/release/aegis-benchmark --scene-environment-check`
and `.build/release/aegis-demo --snapshot-route-check --offscreen` for the
independent lighting controls and authored room. These synthetic checks
do not establish presented cadence or require clustered shading.
