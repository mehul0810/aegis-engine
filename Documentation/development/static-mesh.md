# Static mesh bootstrap format

See [opaque material variants](../adr/0181-opaque-material-variants.md) for the
cooked key, neutral defaults and snapshot pipeline budget exercised by
[the renderer tests](../../Tests/Rendering/SceneSnapshotRendererTests.swift).


These are internal bounded mesh formats for moving one authored static prop through the game-to-Metal path. V1–V8 are JSON packs; two distinct binary formats are documented below. None is a stable SDK, world format, or production material system. The offline glTF compiler below is a deliberately small static-mesh subset, not a general importer.

The file contains a version number (1), `vertices` (each row is world position X/Y/Z in meters and unit normal X/Y/Z), `indices` (unsigned zero-based integers, one triple per triangle), and `linearColor` (linear RGB in [0, 1]). One opaque mesh and one tint are supported per scene. Do not include texture paths, scripts, or executable materials. JSON input is limited to 768 KiB, structural depth 16, and 100,000 scanner tokens. The scanner walks UTF-8, UTF-16, and UTF-32 Unicode scalars; Foundation remains responsible for accepting the JSON encoding. Typed arrays enforce their collection limits while decoding: at most 4,096 vertex rows of at most 12 numbers, 12,288 indices, 16 materials, and 64 submeshes; color vectors contain at most three numbers and are validated as exactly three. File bytes, vertex counts, indices, positions, normals, color and triangles are checked before GPU allocation. Props are decorative; collision remains a separately authored world concern.

V2 appends normalized U/V to each vertex and requires a `baseColor` object with integer `width`, integer `height`, and `srgbRGBA` (base64 of tightly packed RGBA8, starting from the top row, four bytes per pixel). A dimension is at most 256 and the entire JSON is capped at 768 KiB. The renderer uses an sRGB texture so shader sampling decodes to linear. UVs clamp at the edges; alpha is ignored by the opaque pass. V1 remains a tint-only control. No textures are discovered via paths, and no arbitrary image decoders run at load time. Mipmap and compressed delivery are not part of this step.

V3 retains the V2 position/normal/UV rows and adds a required `metallicRoughness` object with numeric `metallic` and `roughness` values in [0, 1]. The `baseColor` object is optional; when present it has the same bounded sRGB encoding as V2 and multiplies `linearColor` after decoding. Without it, `linearColor` is the base. Supplying metallic–roughness fields to V1 or V2 is rejected instead of silently ignoring them. V1 and V2 retain their existing shader path.

V4 requires the V3 factors and at least one of `metallicRoughnessMap` or `normalMap`. Each map is an object with integer `width`, `height`, and `linearRGBA` (base64 of tightly packed RGBA8). The same 1–256 dimension bound and 768 KiB whole-file bound apply. Maps contain linear data, not sRGB. The metallic–roughness map's green and blue channels multiply the scalar roughness and metallic factors respectively; its red and alpha channels are ignored. Its absence uses the scalar factors unchanged. An optional base-color texture continues to use sRGB decoding. UVs clamp and use linear and mip-level filtering.

For mapped materials only, the renderer builds bounded mip levels once when the mesh is uploaded. It averages sRGB base color in linear light, averages material data linearly, includes edge texels at odd dimensions, and renormalizes sampled normals in the shader. A maximum-sized 1,024×1,024 texture's levels total 5,592,404 RGBA bytes before allocation overhead; the legacy JSON 256×256 maximum totals 349,524 bytes. This basic filter does not account for normal variance in roughness or solve highlight aliasing; V1–V3 retain their prior single-level paths.

When `normalMap` is present, each vertex row has twelve numbers: position XYZ, unit normal XYZ, UV, unit tangent XYZ and tangent handedness W. Tangents must be finite, approximately unit and orthogonal to their normals; W must be exactly −1 or +1 and consistent within each triangle. Tangent-space normal RGB is decoded from [0, 255] to [−1, 1], transformed by the tangent frame, and normalized. Each normal-map blue byte must be at least 128, constraining input normals to the positive normal hemisphere. Assets requiring other conventions need conversion before loading. Without a normal map, vertex rows have the V3 eight-number form. Maps on V1–V3 or V4 with no map are rejected. No paths or image decoders are introduced.

V5 replaces the single top-level material with `materials` and `submeshes`. It retains the same vertex and index bounds, UV/tangent convention, map encodings, per-image dimension limit and whole-pack byte cap. Each material has a unique UInt16 `id`, `linearColor`, and optional `baseColor`, `metallicRoughness`, `metallicRoughnessMap`, and `normalMap` fields using the formats above. A mapped material still requires scalar metallic–roughness factors. The material table is limited to 16 entries and the submesh list to 64. Each submesh names an index start, index count, and material ID; ranges must be triangle-aligned, ordered, contiguous, nonempty, cover the entire shared index buffer, and reference a declared material. Every material entry must be referenced at least once; a submesh may reuse a material ID. A normal map on any material makes the shared vertex rows use the twelve-number tangent form. The per-mesh `MaterialHandle` is an identifier in this bounded table; handles do not yet refer to a global material resource shared across separate meshes. V1–V4 retain their prior serialized shape and single-material behavior.

V7 adds an optional linear `emissiveFactor` RGB vector to each material, defaulting to zero and constrained to [0, 1] per channel. The renderer adds this radiance after direct and indirect material lighting, then applies the existing distance haze. Emission does not illuminate other surfaces. Emissive textures, `KHR_materials_emissive_strength`, bloom and global illumination from emissive surfaces remain unsupported. JSON V1–V6 retain their prior shape.

V8 adds scalar `clearcoatFactor` and `clearcoatRoughnessFactor`, each in [0, 1] and defaulting to zero. The offline glTF subset accepts these two values only inside `KHR_materials_clearcoat`; the extension must be listed in `extensionsUsed`, and every other extension input, including clearcoat textures, is rejected before upload. Base color and emissive RGB remain linear factors; embedded base-color pixels are sRGB, while metallic–roughness and normal-map pixels remain linear. Direct clearcoat uses a dielectric GGX lobe (F0 0.04), applies the layer weight once to the base Fresnel blend, and floors clearcoat roughness at 0.05 for the single-sample reference. Without a clearcoat normal texture, base normal maps do not tilt the coat. The existing two-color sky uses a roughness-weighted reflection-to-mean blend; the diffuse image probe attenuates its base diffuse term and keeps direct-light coat highlights, but has no coat specular from the probe. Arbitrary-HDR coat reflections remain unimplemented.

## Binary runtime container V5

`AEGISMSH` is a separate, bounded, little-endian container for one `SceneMesh`. `StaticMeshPack.decode(_:)` and `read(from:)` dispatch to it by its eight-byte signature while preserving JSON V1–V8. The V5 decoder reads binary V1–V4 files. JSON files remain capped at 768 KiB with a 256-pixel texture dimension limit. Binary V2–V5 are capped at 16 MiB and support 1,024-pixel RGBA8 textures; V3 adds per-material normal strength, V4 adds three emissive-factor Floats, and V5 appends two clearcoat-factor Floats. The encoder preserves V3 for materials without emission or clearcoat, selects V4 for emission, and selects V5 when clearcoat factors need storage. This experimental format does not define multi-mesh scenes, cross-file shared materials, compression, LODs, or a stable external SDK.

The 32-byte header stores the signature, container version, header size, section count, flags, exact total byte length, directory offset and entry size, a zero reserved field, and CRC-32 of the section directory plus payload. Tangent mode flags are 0 for no tangent frames, 1 for a frame on every vertex, and 2 for per-vertex presence; in mode 2, a zero `tangent.w` marks absence and a ±1 value marks presence. Mode 2 must contain both present and absent vertices. CRC-32 detects accidental corruption; it does not authenticate content. The six 20-byte directory entries have fixed order and type: vertices, indices, materials, submeshes, image records, and raw image bytes. Each entry records type, zero flags, 8-byte-aligned absolute offset, byte length, record count, and fixed record size. Padding must be zero, sections must follow the canonical aligned layout, section counts and lengths must agree, and the final section must end at the declared file length. Unknown versions, sections, flags, trailing bytes, invalid references, and malformed ranges are rejected.

Vertex records are twelve little-endian Float32 values (position, normal, UV, tangent and handedness), with a zero tangent when the header says tangents are absent. Index records are UInt16. V1/V2 material records store the UInt16 handle, a factor-presence flag, linear RGB, metallic/roughness factors, and three UInt16 references to image records; `0xFFFF` means no image. V3 appends a finite normal-strength Float, V4 appends three emissive-factor Floats, and V5 appends clearcoat factor and roughness Floats; each version retains the zero reserved field. Submesh records contain UInt32 index start/count, UInt16 material handle, and a zero reserved field. Image records store the sRGB base-color, linear metallic–roughness, or linear normal-map kind; dimensions; and an exact offset/length into the tightly packed raw RGBA8 image section.

Per mesh, the binary decoder allows at most 4,096 vertices, 12,288 indices, 16 materials, 64 submeshes, and 48 images. Binary V1 remains limited to 1 MiB, 256-pixel dimensions, and 384 KiB each for base-color and combined linear images. Binary V2–V5 allow dimensions up to 1,024, with aggregate decoded base-color bytes capped at 4 MiB and aggregate linear material and normal-map bytes capped at 8 MiB. The 16 MiB file limit includes geometry, metadata, padding, and both image budgets. Images are not decompressed during runtime loading. The decoder validates the version-specific file, section, dimension, and image budgets before constructing `SceneMesh`; the renderer accounts for actual texture mip bytes against its existing 256 MiB standard resource budget.

The offline glTF/GLB compiler writes V6 JSON and sectioned binary V3 for ordinary materials, selects V7/V4 for nonzero emission, and V8/V5 when clearcoat values need storage. The compact `AEGMSHBN` writer stays at V1/V2 without emission or clearcoat, selects V3 for emission, and selects V4 for clearcoat. Binary output supports the V2–V5 texture limits; the JSON serializer retains the 256-pixel and 768 KiB limits:

    swift run -c release aegis-benchmark --compile-static-gltf-binary input.gltf output.agmesh
    swift run -c release aegis-benchmark --compile-static-glb-binary input.glb output.agmesh
    swift run -c release aegis-benchmark --convert-static-mesh-json input.json output.agmesh

The output is still created without following a destination symlink or overwriting an existing file. Import and package-size comparisons on representative art, visible rendering, and physical upload/residency measurements remain open.

V3–V8 opt the decorative mesh into an experimental opaque GGX metallic–roughness shader. V5–V8 can select among their bounded material table per submesh; V6–V8 retain per-material normal strength; V7–V8 retain emissive factor; V8 also retains scalar clearcoat. This is not yet a global material system. The optional fixed directional map can shadow the sun; the local point light remains unshadowed. Without an environment, a small constant diffuse ambient is a placeholder. An opt-in [analytic environment](../adr/0007-analytic-environment-reference.md) supplies approximate indirect lighting but is not image-based reflection or a probe system. Base and clearcoat roughness below 0.05 are evaluated as 0.05 for direct light to avoid a singular highlight; extreme HDR results are bounded to the finite RGBA16Float range. The shader does not support occlusion maps, emissive textures, clearcoat maps, calibrated exposure or transparent materials. It does not establish glTF conformance or photorealistic art quality. Factor and map-channel conventions follow the [Khronos metallic–roughness model](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html) and [clearcoat extension](https://github.com/KhronosGroup/glTF/blob/main/extensions/2.0/Khronos/KHR_materials_clearcoat/README.md), while the runtime format and normal-map restrictions remain AEGIS-specific.

## Preflight an exported prop

Run the offline checker before importing a pack. It reports embedded maps both in the legacy top-level V1–V4 layout and in V5–V8 material entries, then asks the same runtime decoder to validate the complete pack.

    swift run -c release aegis-benchmark --static-mesh-preflight "/path/to/prop.json"

It reports the actual JSON file size, the embedded byte count and dimensions of each map, and remaining capacity or overage. A file that fits is checked by the same runtime decoder used by the engine. The preflight leaves the file unchanged and runs without a window or Metal device. Files above the 1.5 MiB inspection ceiling receive a size diagnostic from file metadata without a texture breakdown.

Plan texture budgets together. A 256×256 RGBA8 map needs 349,528 Base64 bytes before JSON overhead. Two such maps and one 128×128 map need **786,440 bytes for the payloads alone**, eight bytes above the 768 KiB cap. Compacting the JSON cannot make that set fit. Re-exporting the third map at 96×96 leaves 38,224 bytes for geometry, metadata, whitespace and encoding overhead. Use the preflight on the final export to confirm it fits.

## Compile a static glTF subset

The offline compiler accepts one glTF 2.0 JSON file with one embedded buffer, or a GLB 2.0 container with one JSON and one BIN chunk. It supports one scene, one identity node, one mesh, and 1–16 indexed triangle primitives with bounded positions, normals, UVs and optional authored tangents. Opaque base color can use an embedded PNG or JPEG; metallic–roughness and normal maps use embedded 8-bit RGB or opaque RGBA PNG. Normal maps require UV set 0, an authored float VEC4 tangent on each mapped primitive, and a positive normal hemisphere. JSON V6–V8 and sectioned binary V3–V5 retain finite Float `normalTexture.scale` values; V7/V4 and later retain core `emissiveFactor`; V8/V5 also retain scalar clearcoat factors. Only `KHR_materials_clearcoat.clearcoatFactor` and `clearcoatRoughnessFactor` are accepted, each in [0, 1]; the extension must appear in root `extensionsUsed`. `clearcoatTexture`, `clearcoatRoughnessTexture` and `clearcoatNormalTexture`, along with all other glTF extensions, remain unsupported. The renderer scales tangent X/Y and uses overflow-safe normalization; values that cannot be represented as finite Float are rejected. Normal pixels remain unchanged. All textures on a material with a metallic–roughness or normal map require trilinear minification (9987); base-color-only materials use linear minification (9729). Magnification must be linear and wrapping clamp-to-edge. An image cannot serve both color and linear-data roles. The importer does not generate mapped tangents or implement general glTF, external resources, skinning, animation, transparency or a full scene graph.

Compiler inputs are bounded to 24 MiB and the embedded buffer to 16 MiB. Decoded base-color data has a 4 MiB aggregate budget and combined linear material data has an 8 MiB aggregate budget. JSON V8 remains limited to 768 KiB and 256-pixel textures; the sectioned AEGISMSH V5 output supports 1,024-pixel textures within its 16 MiB container limit. The legacy AEGMSHBN V4 path retains its smaller file and image limits. Input bounds and output format constraints apply separately, so an accepted source may still be too large to serialize to a chosen output. Verify a particular asset using the selected export and runtime decoder.


    swift run -c release aegis-benchmark --compile-static-gltf "/path/to/prop.gltf" "/path/to/prop.mesh.json"
    swift run -c release aegis-benchmark --compile-static-glb "/path/to/prop.glb" "/path/to/prop.mesh.json"

The command reads only a bounded regular file without following a symlink and creates a new output without overwriting an existing file. JSON output is validated again by `StaticMeshPack.decode`. A consumer loads that single mesh with `StaticMeshPack.read(from:)` or `decode(_:)`, then passes it as `decoration:` to `StreetRenderer`, `NativeStreetApp.run`, or `probeWindow`. A multi-material V5–V8 mesh remains one renderer input; materials are selected by its submesh table. Synthetic regressions check deterministic JSON/GLB parity, pack round-trips, range rejection, and visible clearcoat changes with hosted/direct renderer parity when Metal is available; no-device environments skip those checks. The compiler does not generate tangents for normal mapped primitives. No rights-cleared production vehicle/building asset or complete artist export pipeline is included.

## Reduce interior panel fans

For the opaque static subset, opt into the [planar cook](../adr/0284-planar-asset-level.md)
to remove redundant centre vertices from eligible four-triangle panels.
Supply a new output path. These examples use equivalent supported source
encodings.

```sh
.build/release/aegis-benchmark --compile-static-gltf panels.gltf panels.full.json
.build/release/aegis-benchmark --compile-static-gltf panels.gltf panels.low.json --planar-lod
.build/release/aegis-benchmark --compile-static-glb-binary panels.glb panels.low.mesh --planar-lod
.build/release/aegis-benchmark --asset-pipeline-report panels.gltf --planar-lod
```

Use `--compile-static-gltf-binary` for sectioned binary from glTF JSON.
Keep the default full level if the tool reports no eligible fan. The
legacy `--binary` flag and mask command do not support this option.
Use the [manifest driver](asset-manifest-v1.md#cook-a-second-geometric-detail-level)
to bind a full batch to one profile. The optional `planarLOD` field in
the timing report identifies a reduced mesh. As before, its
`decodeBinary` and `binaryBytes` fields describe the legacy binary
re-encoding. Measure sectioned packs separately.

Run the [original room and street comparison](../../Scripts/test-blender-architecture.py)
on a Metal Mac using Blender 5.3.x. The runner opens fresh background
processes, disables automatic execution, creates two separate procedural
exports and compares both geometry levels at two fixed cameras per scene.
For inspection, pass `--output` with a new private directory to keep the
sources, versioned manifests, compiled outputs and offscreen previews.

```sh
swift build -c release -j 2 --only-use-versions-from-resolved-file
python3 Scripts/test-blender-architecture.py /Applications/Blender.app/Contents/MacOS/Blender .build/release
```

## Legacy AEGMSHBN binary encoding

Append `--binary` to either compile command to write a binary pack. A game reads it with
the same `StaticMeshPack.read(from:)` or `decode(_:)` API. Use `encodeBinary(_:)` when
a tool already has a validated `SceneMesh`. JSON output remains the default and
`--static-mesh-preflight` remains a JSON inspection command.

All integers are unsigned 16-bit little-endian and all floats are little-endian IEEE 754
binary32. There is no padding. Sections occur in this order.

| Section | Layout |
| --- | --- |
| Header | ASCII `AEGMSHBN`, version 1, vertex count, index count, submesh count, material count |
| Vertices | Twelve floats each, in position XYZ, normal XYZ, UV, tangent XYZW order. Four zeros mean no tangent. |
| Indices | One integer per index |
| Submeshes | Three integers each for index start, index count and material ID |
| Materials | Each starts with material ID, flags, and linear RGB. Flag bits 0–3 enable scalar metallic/roughness, sRGB base color, linear metallic–roughness, and linear normal, respectively. The enabled payloads appear in bit order. Factors are two floats. Maps are width, height and tightly packed RGBA8. V2 adds normal strength, V3 adds three emissive-factor floats, and V4 appends clearcoat factor and roughness floats. |

This AEGMSHBN format inherits the 768 KiB file budget and the renderer's existing mesh and map
limits. The glTF/GLB binary export also inherits the current intermediate V5 and image
import limits. Binary encoding removes text and Base64 at runtime. Compression, shared images,
arbitrary glTF, material streaming, and production asset size remain separate work.

## Measure an asset through the pipeline

    swift run -c release aegis-benchmark --asset-pipeline-report "/path/to/prop.glb"

The report uses the normal bounded glTF or GLB importer. It checks identical
V5 and binary decoded meshes and reports source, V5, binary, and logical
uploaded resource sizes. It samples V5 compilation and each decode path
12 times after four warmups. Compilation includes validation inside the
existing compiler.

On Metal, the report measures one empty and one loaded renderer startup.
Each includes shader and pipeline setup, and the second can benefit from
caches. Nearby `currentAllocatedSize` readings describe the device's reported
allocation deltas. The logical table estimate is reported separately.
The registered mesh timing breakdown measures CPU packing and buffer
creation, texture lookup or mip generation and upload, and material
pipeline creation. It excludes built-in street materials and timing is
off by default for game consumers. The timings measure CPU work.

The report samples the benchmark process's physical footprint and Metal's
device allocation counter before creating renderers, with the empty renderer
live, with both live, after the offscreen preview, and after the renderers and
preview resources leave their autorelease pool. Process footprint covers the
whole process. Metal allocation is a separate device counter and can overlap
with footprint on unified memory. Read them separately, without assuming
monotonicity, immediate cache eviction, or per-mesh attribution. A failed
footprint query omits that reading. The final sample captures immediate teardown,
with the source and decoded asset still available to the caller.

In one release run on an Apple M1 Max, the eight-vertex GLB fixture
reported 5.19 MiB of process footprint before renderer setup, 14.81 MiB
after preview, and 12.06 MiB immediately after release. The Metal counter
reported 64 KiB, 1,520 KiB, and 720 KiB at those stages. The empty and
both-live observations each reported 384 KiB of Metal allocations, so this
workload does not resolve the tiny mesh's individual allocation cost.

The common 256 × 256 offscreen preview checks that the mesh changes the
empty image. It samples serial CPU encode time and GPU command time
without readback in the timed samples. This workload exercises the real
mesh upload and draw path. Interactive frame pacing and production asset
performance need representative gameplay and hardware trials.

    python3 Scripts/test-asset-pipeline-report.py /path/to/aegis-benchmark

The regression creates equivalent original glTF and GLB fixtures, verifies
the report schema and timing counts, and checks that the containers produce
the same sizes and visible preview coverage.
It also runs the same eight-vertex geometry with scalar materials and no
texture. That asset must still change the preview and report geometry and
material setup time, with zero registered texture requests, uploads, bytes,
and setup time. The textured fixtures must report one 2 × 2 RGBA8 upload
of 16 logical bytes and a positive CPU setup time. The check distinguishes
an unused setup phase from one that did work without imposing a speed target.

In one M1 Max release run, the equivalent tiny fixtures produced 859 bytes
of V5 JSON, 506 binary bytes, 592 logical resource bytes, and 6,826 changed
preview pixels. Median V5 decode was approximately 0.04 ms and median
binary decode approximately 0.002 ms. These eight-vertex results cover one
synthetic asset and should not be extrapolated to a production model.

### Share identical resident textures

A registered `SceneMeshResourceTable` can opt in with
`shareIdenticalTextures: true`. The renderer shares immutable textures
when size, pixel format, mip policy, and authored bytes match. Static
lab decoration and frontage uploads keep their existing behavior.
A caller can supply `logicalByteBudget` before creating a renderer. The default
is 8 MiB. Use the remaining budget after subtracting any older tables whose
assets are still in use. The table's conservative registration budget charges each map even
when an upload is shared.

`StreetRenderer.meshTextureUploads` reports requested and created textures
plus logical RGBA8 bytes across their uploaded mip levels. Add
`--share-identical-textures` to the asset pipeline report to measure the
same source with sharing enabled. The matched Metal regression reduces
seven uploads to four and 104 mip bytes to 60, with byte-identical
rendered output. It also separates sRGB from linear data and single
level from mipmapped storage even when the input bytes match.

Keys and CPU source bytes used for matching are released after renderer
setup. This scope shares uploads inside one renderer. Cross-session
ownership, eviction, streaming, and measured physical residency remain
separate gates.

For the eight-vertex GLB fixture on the M1 Max, one loaded startup took
1.045 ms. Registered geometry setup took 0.005 ms, texture setup
0.045 ms, and material pipeline creation 0.136 ms. The remaining startup
includes shared renderer initialization and other work. Timings vary with
pipeline caches and do not establish a production upload budget.


## Reuse material pipelines

Set `shareMaterialPipelines: true` on the registered mesh table or run
`aegis-benchmark --asset-pipeline-report INPUT --share-material-pipelines`.
The report separates pipeline requests from Metal pipeline creation calls.
Reuse is scoped to one renderer and one exact shader variant. Compare
texture sharing independently if measuring setup. See
[the pipeline reuse decision](../adr/0054-renderer-local-mesh-pipelines.md).

Across five alternating release runs per mode on the M1 Max storefront,
four requests led to four creation calls with sharing off and two with
sharing on. Median measured time inside the creation calls was 0.154 ms
and 0.143 ms, respectively. The 256 × 256 preview covered 6,869 pixels in
both modes. These small setup differences are specific to the fixture.

## Run the original storefront fixture

Generate the storefront from this repository using Python's standard library.
The source defines a 6.2 m façade with a 1.4 m doorway, side returns, trim,
opaque inset panels, and procedural masonry color and roughness maps.

    python3 Scripts/generate-storefront-fixture.py /tmp/aegis-storefront.gltf
    swift run -c release aegis-benchmark --compile-static-gltf /tmp/aegis-storefront.gltf /tmp/aegis-storefront.mesh.json
    swift run -c release aegis-benchmark --asset-pipeline-report /tmp/aegis-storefront.gltf

For a pinned consumer check, copy `Samples/PinnedScene` to a separate directory,
replace its bundled `Fixtures/left.mesh.json` with the compiled V5 file, and
set the first placement's translation in `Fixtures/scene.json` to
`[-3, 0, -5]`. Keep the sample's GitHub dependency pin and run
`swift run -c release PinnedScene --play-render-check` from the copy.
The two views compare the first placement with the same-pose image that omits it.

On the M1 Max, the fixture compiled to 240 vertices, 120 triangles, and four
materials. It used 243,073 bytes as V5 JSON and 143,458 bytes in binary.
The 256 × 256 preview changed 6,869 pixels. The Metal allocation counter
increased by 192 KiB between the empty and both-live renderer samples.
The pinned sample changed 4,486 and 4,243 pixels in the two views, and reset
restored identical pixels. The fixture is synthetic and the checks are
offscreen. A visible production asset and its resource cost remain open.


To check the same registration budget from the command line, run
`aegis-benchmark --asset-pipeline-report INPUT --mesh-budget-bytes BYTES`.
The report has separate fields for the table charge and configured budget.
An oversize table fails before Metal device setup. This budget counts logical
mesh resources. The benchmark's separate device and process counters include
driver overhead.

## Mesh handles and command lifetime

Each immutable registration table scopes its own handles. For offscreen
renderer replacement, use a retaining Metal command buffer for any draw that
must outlive its renderer. Keep the caller-owned output and readback targets
through completion, and budget for old and new resources to overlap until
that command finishes. The physical Metal regression holds one command
behind a shared event, drops its renderer, and submits a second draw with
the same handle and a different material. Both readbacks keep their own
material. The offscreen session also supports replacing an existing static
handle on the same queue, keeping unrelated meshes installed. The offscreen
session can install or evict individual handles under its active and retired
budgets. Native scheduling remains open.

Run `aegis-benchmark --offscreen-overlap-check` to exercise the bounded
replacement session. It compares whole-table and single-mesh replacement
under an aggregate logical budget and retires the old charge when its
retaining Metal command finishes.
See [the resource lifetime decision](../adr/0052-offscreen-mesh-replacement.md)
for ownership and measurement scope.

On the M1 Max, the two-mesh control charged 840 logical bytes during
whole-table replacement and 630 during single-mesh replacement. Both
settled at 420 bytes. One fixed-order release run measured 0.354 ms and
0.037 ms of CPU setup respectively at the same 256 × 256 output. The
comparison excludes driver residency and game workload costs.

## Resolve meshes referenced by a scene

`SceneMeshAssetCatalog` loads the unique mesh IDs used by a `SceneDocument`. The consuming game supplies the ID-to-URL policy; scene JSON never supplies paths. Each final file entry is opened with no-follow and nonblocking flags, checked as a regular file through its opened descriptor, and read through `StaticMeshPack`'s bounded reader. The catalog passes the remaining aggregate source-byte allowance to the reader before it materializes or decodes each pack. The game remains responsible for resolver path policy, including any desired containment or ancestor-directory symlink restrictions.

```swift
let catalog = try SceneMeshAssetCatalog.load(for: document) { identifier in
    gameBundle.url(forResource: meshName(for: identifier), withExtension: "agmesh")
}
let rendererMeshes = catalog.assets.map {
    SceneRenderMesh(identifier: $0.identifier, mesh: $0.mesh)
}
```

The standard catalog budget permits 128 unique meshes and 64 MiB of combined source files for one load. Games can choose another budget up to the documented hard limits in `SceneMeshAssetCatalogBudget`. The catalog also caps retained logical mesh payload at 128 MiB by default. Logical bytes exclude allocator overhead, temporary decode memory and GPU resources; this does not measure physical memory or peak decoding usage. On a Metal-capable host, the candidate creates a renderer, submits a frame and checks same-frame readback.

### Opt-in cutouts and texture uploads

The ordinary opaque compiler and render paths retain their previous
formats. For the independent [cutout envelope](../adr/0130-static-material-alpha-contract.md)
use [StaticCutoutPass](../../Sources/Render/StaticCutoutPass.swift) with its
[Metal entry points](../../Shaders/Geometry/Cutout.metal) and
[depth controls](../../Tests/Rendering/CutoutPassTests.swift).

[BlockTextureUpload](../../Sources/Render/BlockTextureUpload.swift)
takes a contiguous RGBA8 fallback and optional BC1 sRGB color, BC4 linear
red or BC5 linear XY blocks. Supply largest level first, without padding,
from 4 to 1,024 pixels per axis, with one to nine block-aligned levels.
Stop at or before 4 × 4. A caller supplying BC5 reconstructs positive Z
after sampling. The caller owns both representations and verifies content
equivalence. Exact lengths are checked before allocation. Neither arbitrary
images nor containers are encoded by the uploader. Keep the last texture on
failure. The logical upload budget applies to the selected byte payload.
Account separately for the returned texture and in-flight generations.
Run the [paving controls](../../Tests/Rendering/CompressedTextureTests.swift)
with the commands in TESTING.md.
