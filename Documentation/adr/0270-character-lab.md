# ADR 0270: Render one fitted character as a set of skinned parts

## Context

One clothed Character Lab actor exceeds the vertex and index limits of
one scene mesh. The hair, eyes, skin and garments also need different
materials. Independent pose clocks would let the face and clothing separate
during playback.

## Decision

Keep the existing mesh limits. Accept up to 24 indexed bindings on one
identical skeleton through a public experimental overload in
[`SceneSnapshotRenderer`](../../Sources/Render/SceneSnapshotRenderer.swift).
Validate visibility, uniqueness and common previous and current placement
before acquiring skin streams. Encode one pose across those streams. Use
one [directional shadow map](0269-snapshot-skin-shadow.md) for the whole
actor and charge a separate shadow draw for every caster. The stage receives
the shadow. For the detailed pair, the skin also samples that same map with
a normal bias and a bounded 5 × 5 filter. If the key is absent or inactive,
the renderer uses the skin shader without the shadow texture.

The [sample](../development/character-lab.md) uses AegisAssets to read one bounded regular
file with a 32 MiB ceiling, verifies its digest and validates the fixed
layout before rendering. It admits seven material slots for ACL2 or nine
for the ACL3 close-ups of M00, F00 and the 185 cm M01 fit, 7 to 24 mesh
parts, one stage, at most one prop, 50 scene and shadow draws and 128 MiB of logical renderer resources.
These limits apply per renderer. When switching characters the previous
one stays alive until the replacement is ready. Driver memory, decoding,
render targets and process peak memory are separate.

The detailed lab can issue a single additional full-screen draw after the
scene to reduce a 2× color image in linear light. It owns one reusable
color and depth pair up to 2560 × 3584 or 3840 × 2160, at most 70 MiB of logical texels outside
the renderer budget. Synchronous frame completion protects reuse. A missing
pipeline or denied allocation keeps the single-sample path operational.
The lab caches the result for unchanged dimensions so that the selected
sample count stays consistent for a capture.

## Consequences

The path uses serial direct rendering and linear skinning. It does not
extend the single-skin temporal history contract, promise a stable character
file format or change how existing games select a renderer. The rendering
tests `testMultipartSkinSharesOnePoseAndRejectsPartialFrames` and
`testMultipartShadowChargesEveryCasterAndHonorsDrawLimit` cover the
shared pose and shadow budget.

The sample opts into portrait materials by part identifier. The renderer
rejects missing identifiers and mismatched skin profile handles. It only
loads the pinned portrait shader extension for that path. The single-mesh
artifact and ordinary ACL2 selection stay unchanged.


## Shared scenes

The inspector and CLI use one session. Up to four immutable packs and
their renderers can serve several roles, each with a separate pose phase.
Acquire the entire replacement before switching. Reuse only byte-matched
group assets on the same ledger. Release the previous hero's optional
scratch targets when changing the lead or leaving the scenario. For a
conversation, share a single depth target across all submissions and
resolve only the completed group. Each actor still has a separate shadow
pass. This approach does not model cross-actor shadowing or parallel
crowd deformation. Sample roles and scene controls stay outside the
reusable engine products.
