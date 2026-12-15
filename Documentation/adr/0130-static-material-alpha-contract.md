# ADR 0130: V1 static material alpha coverage

## Decision

The offline importer uses `StaticMaterialAlphaV1` to interpret base-color opacity before selecting an output format. V1 identifies the CPU coverage rule. Existing mesh pack version numbers keep their current meanings.

| Source mode | Static import behavior |
| --- | --- |
| Omitted or `OPAQUE` | Full coverage. Keep the existing unit-alpha factor and fully opaque base-color image requirements. The static subset rejects an explicit cutoff on opaque materials. |
| `MASK` | Compare the normalized linear alpha byte times the linear factor alpha against the cutoff. Equality survives. Factor alpha defaults to one and the cutoff defaults to 0.5. A finite cutoff above one discards every sample. |
| `BLEND` | Report an unsupported blend operation. |

Base-color RGB uses sRGB. Coverage uses unassociated alpha without an sRGB transfer. The static importer rejects malformed numeric fields and unknown modes. It rejects mask output explicitly because neither V5 JSON nor the current binary pack records the mode and cutoff. Where a texture is absent, the reference alpha byte is 255.

## Evidence and next gate

The original grille in `Tests/Fixtures/AlphaMaskV1/grille.gltf` uses the bounded compiler's input conventions and contains a four-by-four RGBA PNG on one quad. Each row's alpha bytes are 255, 0, 128 and 127. At cutoff 0.5 the first and third columns survive. The existing CPU mip builder averages each adjacent pair to the same byte, 128. Coverage grows from 8/16 to 4/4 and then 1/1. A single scale applied to equal mip texels cannot recover the two missing gaps. This measures texels at their centers. Screen-space filtering and depth require a render check.

An opaque control with the same geometry, UVs and RGB and with all alpha bytes set to 255 compiled to both V5 JSON and binary v2. The masked source stopped with the expected diagnostic before either output file was created.

The next gate is a reviewed pack revision that round-trips the mode, cutoff, factor and straight-alpha base-color image, rejects unknown versions and continues to read legacy packs as opaque. The existing opaque image decoder draws into premultiplied RGB. A mask decoder must verify straight RGB and linear alpha separately, including partially transparent pixels. Keep mask packs out of opaque-only consumers until they can select a depth-writing cutout pipeline. Then compare the grille and its opaque control at multiple distances against a backdrop and an occluder.

## Texel coverage control

`MaterialMipChain.makeCutout` accepts straight sRGB and linear alpha, capped
at 1024 × 1024 by the existing texture policy. It weights linear-light RGB
by opacity before averaging to exclude hidden colours. At each reduction
the target count is base coverage times level area, rounded to nearest
with ties up. A 256-bin histogram ranks reduced alpha values and splits
ties evenly in raster order. Only values on the wrong side of the threshold
are moved to the nearest passing or failing byte.

Run `swift test --filter StaticMaterialAlphaV1Tests`. The grille control
requires 8, 2 and 1 survivors and both columns of holes at the base level.
A 7 × 5 sweep requires the nearest achievable count for every initial
coverage from 0 to 35. This policy preserves counts at texel centres.
It does not guarantee silhouette placement or filtered coverage. The pack
and depth-writing render gates above remain open.
