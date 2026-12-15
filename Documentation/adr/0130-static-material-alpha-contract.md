# ADR 0130: V1 static material alpha coverage

## Decision

The offline importer uses `StaticMaterialAlphaV1` to interpret base-color opacity before selecting an output format. V1 identifies the CPU coverage rule. Existing mesh pack version numbers keep their current meanings.

| Source mode | Static import behavior |
| --- | --- |
| Omitted or `OPAQUE` | Full coverage. Keep the existing unit-alpha factor and fully opaque base-color image requirements. The static subset rejects an explicit cutoff on opaque materials. |
| `MASK` | Compare the normalized linear alpha byte times the linear factor alpha against the cutoff. Equality survives. Factor alpha defaults to one and the cutoff defaults to 0.5. A finite cutoff above one discards every sample. |
| `BLEND` | Report an unsupported blend operation. |

Base-color RGB uses sRGB. Coverage uses unassociated alpha without an sRGB transfer. The static importer rejects malformed numeric fields and unknown modes. The opaque compiler rejects mask output because its mesh payload lacks the mode and cutoff. Use the opt-in envelope below. Where a texture is absent, the reference alpha byte is 255.

## Original opaque path

The original grille in `Tests/Fixtures/AlphaMaskV1/grille.gltf` uses the bounded compiler's input conventions and contains a four-by-four RGBA PNG on one quad. Each row's alpha bytes are 255, 0, 128 and 127. At cutoff 0.5 the first and third columns survive. The existing CPU mip builder averages each adjacent pair to the same byte, 128. Coverage grows from 8/16 to 4/4 and then 1/1. A single scale applied to equal mip texels cannot recover the two missing gaps. This measures texels at their centers. Screen-space filtering and depth require a render check.

An opaque control with the same geometry, UVs and RGB and with all alpha bytes set to 255 compiled to both V5 JSON and binary v2. The masked source stopped with the expected diagnostic before either output file was created.

The separate pack below round-trips the mode, cutoff, factor and straight-alpha base-color image, rejects unknown versions and keeps legacy packs opaque. The existing opaque image decoder draws into premultiplied RGB. A mask decoder must verify straight RGB and linear alpha separately, including partially transparent pixels. Keep mask packs out of opaque-only consumers.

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
It does not guarantee silhouette placement or filtered coverage. The pass below tests depth at two projected sizes.

## Opt-in cutout envelope and pass

Call `GLTFStaticMeshCompiler.compileMask` with one embedded JSON glTF
and decode the returned bytes with `StaticMaskPack.decode`. The standalone
V1 envelope begins with the eight bytes `AEGISMK1`, followed by little-endian
binary64 cutoff and opacity factor, a bounded mesh binary and a 32-byte
SHA-256 digest of all preceding bytes. This detects corruption only.
Authenticate external assets separately. Use the existing opaque compiler
for earlier formats. It continues to reject MASK, and BLEND stays unsupported.

The mask path requires one material with an embedded straight RGBA8 PNG.
The cutout renderer only shades base color and RGB factor. It rejects
mapped normals and metallic-roughness maps. It ignores scalar BRDF terms.
The render policy overrides glTF filtering with nearest texel and nearest
mip, clamp to edge. Alpha uses the first surviving byte at the supplied
cutoff and factor, including the always-pass and always-fail cases.

On unified-memory Metal devices create `StaticCutoutPass` at setup with
the decoded mesh, cutoff and factor. Use a single-sample RGBA8 sRGB
target and depth32Float cleared to one. Supply the mesh-to-clip matrix
on each encode. Keep the previous pass on setup failure. Restore pipeline,
depth, culling and bindings before unrelated draws. Passing the mesh
alone to an opaque renderer would lose the envelope's alpha semantics.

Run `AEGIS_MEASURE_CUTOUT=1 swift test -j 2 --filter 'StaticMaterialAlphaV1Tests|CutoutPassTests'`.
The original 4×4 grille covers 2,048 of 4,096 samples and two of four
at the first mip. Draw the background last to verify depth writes, and
a foreground occluder first to verify depth rejection. Five warmups
precede 30 measured commands per mode and size. Require p95 below
33.34 ms and less than four MiB for the targets and readback combined.

Run the compiler against a new output path after a release build.

    .build/release/aegis-benchmark --compile-static-gltf-mask Tests/Fixtures/AlphaMaskV1/grille.gltf grille.agmask
    python3 Scripts/test-static-gltf-compiler.py .build/release/aegis-benchmark

The CLI decodes the pack before writing and refuses to overwrite a file.
The regression uses a disposable directory to reject BLEND, repeat the
valid cook twice, and compare bytes after an attempted overwrite.
