# Static mesh bootstrap format

This is an internal bootstrap format to move one authored static prop through the complete game-to-Metal path. It is not a stable SDK, a world format, or a production material system. The offline glTF compiler below is a deliberately small static-mesh subset, not a general importer.

The file contains a version number (1), `vertices` (each row is world position X/Y/Z in meters and unit normal X/Y/Z), `indices` (unsigned zero-based integers, one triple per triangle), and `linearColor` (linear RGB in [0, 1]). One opaque mesh and one tint are supported per scene. Do not include texture paths, scripts, or executable materials. File bytes, vertex counts, indices, positions, normals, color and triangles are checked before GPU allocation. Props are decorative; collision remains a separately authored world concern.

V2 appends normalized U/V to each vertex and requires a `baseColor` object with integer `width`, integer `height`, and `srgbRGBA` (base64 of tightly packed RGBA8, starting from the top row, four bytes per pixel). A dimension is at most 256 and the entire JSON is capped at 768 KiB. The renderer uses an sRGB texture so shader sampling decodes to linear. UVs clamp at the edges; alpha is ignored by the opaque pass. V1 remains a tint-only control. No textures are discovered via paths, and no arbitrary image decoders run at load time. Mipmap and compressed delivery are not part of this step.

V3 retains the V2 position/normal/UV rows and adds a required `metallicRoughness` object with numeric `metallic` and `roughness` values in [0, 1]. The `baseColor` object is optional; when present it has the same bounded sRGB encoding as V2 and multiplies `linearColor` after decoding. Without it, `linearColor` is the base. Supplying metallic–roughness fields to V1 or V2 is rejected instead of silently ignoring them. V1 and V2 retain their existing shader path.

V4 requires the V3 factors and at least one of `metallicRoughnessMap` or `normalMap`. Each map is an object with integer `width`, `height`, and `linearRGBA` (base64 of tightly packed RGBA8). The same 1–256 dimension bound and 768 KiB whole-file bound apply. Maps contain linear data, not sRGB. The metallic–roughness map's green and blue channels multiply the scalar roughness and metallic factors respectively; its red and alpha channels are ignored. Its absence uses the scalar factors unchanged. An optional base-color texture continues to use sRGB decoding. UVs clamp and use linear and mip-level filtering.

For mapped materials only, the renderer builds bounded mip levels once when the mesh is uploaded. It averages sRGB base color in linear light, averages material data linearly, includes edge texels at odd dimensions, and renormalizes sampled normals in the shader. A maximum-sized texture's levels total 349,524 RGBA bytes before allocation overhead. This basic filter does not account for normal variance in roughness or solve highlight aliasing; V1–V3 retain their prior single-level paths.

When `normalMap` is present, each vertex row has twelve numbers: position XYZ, unit normal XYZ, UV, unit tangent XYZ and tangent handedness W. Tangents must be finite, approximately unit and orthogonal to their normals; W must be exactly −1 or +1 and consistent within each triangle. Tangent-space normal RGB is decoded from [0, 255] to [−1, 1], transformed by the tangent frame, and normalized. Each normal-map blue byte must be at least 128, constraining input normals to the positive normal hemisphere. Assets requiring other conventions need conversion before loading. Without a normal map, vertex rows have the V3 eight-number form. Maps on V1–V3 or V4 with no map are rejected. No paths or image decoders are introduced.

V5 replaces the single top-level material with `materials` and `submeshes`. It retains the same vertex and index bounds, UV/tangent convention, map encodings, per-image dimension limit and whole-pack byte cap. Each material has a unique UInt16 `id`, `linearColor`, and optional `baseColor`, `metallicRoughness`, `metallicRoughnessMap`, and `normalMap` fields using the formats above. A mapped material still requires scalar metallic–roughness factors. The material table is limited to 16 entries and the submesh list to 64. Each submesh names an index start, index count, and material ID; ranges must be triangle-aligned, ordered, contiguous, nonempty, cover the entire shared index buffer, and reference a declared material. Every material entry must be referenced at least once; a submesh may reuse a material ID. A normal map on any material makes the shared vertex rows use the twelve-number tangent form. The per-mesh `MaterialHandle` is an identifier in this bounded table; handles do not yet refer to a global material resource shared across separate meshes. V1–V4 retain their prior serialized shape and single-material behavior.

V3–V5 opt the decorative mesh into an experimental opaque GGX metallic–roughness shader. V5 can select among its bounded material table per submesh; this is not yet a global material system. The optional fixed directional map can shadow the sun; the local point light remains unshadowed. Without an environment, a small constant diffuse ambient is a placeholder. An opt-in [analytic environment](../adr/0007-analytic-environment-reference.md) supplies approximate indirect lighting but is not image-based reflection or a probe system. Roughness below 0.05 is evaluated as 0.05 for direct light to avoid a singular highlight; extreme HDR results are bounded to the finite RGBA16Float range. The shader does not support occlusion maps, calibrated exposure or transparent materials. It does not establish glTF conformance or photorealistic art quality. The factor and map-channel convention follows the [Khronos metallic–roughness model](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html), while the runtime format and normal-map restrictions remain AEGIS-specific.

## Preflight an exported prop

Run the offline checker before importing a pack. It reports embedded maps both in the legacy top-level V1–V4 layout and in each V5 material entry, then asks the same runtime decoder to validate the complete pack.

    swift run -c release aegis-benchmark --static-mesh-preflight "/path/to/prop.json"

It reports the actual JSON file size, the embedded byte count and dimensions of each map, and remaining capacity or overage. A file that fits is checked by the same runtime decoder used by the engine. The preflight leaves the file unchanged and runs without a window or Metal device. Files above the 1.5 MiB inspection ceiling receive a size diagnostic from file metadata without a texture breakdown.

Plan texture budgets together. A 256×256 RGBA8 map needs 349,528 Base64 bytes before JSON overhead. Two such maps and one 128×128 map need **786,440 bytes for the payloads alone**, eight bytes above the 768 KiB cap. Compacting the JSON cannot make that set fit. Re-exporting the third map at 96×96 leaves 38,224 bytes for geometry, metadata, whitespace and encoding overhead. Use the preflight on the final export to confirm it fits.

## Compile a static glTF subset

The offline compiler accepts one glTF 2.0 JSON file with one embedded base64 buffer, or a GLB 2.0 container with one JSON chunk and one BIN chunk. The container layout follows the [Khronos glTF 2.0 specification](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html). Both formats must describe one scene, one identity node, one mesh, and 1–16 indexed triangle primitives. Each primitive supplies float `POSITION` and unit float `NORMAL` attributes, optional float `TEXCOORD_0`, and one opaque metallic–roughness material. Positions are limited to ±1024 metres, UVs to 0…1, normals must be approximately unit length, and combined geometry must fit the V5 limits of 4096 vertices and 12,288 indices. The compiler converts the primitives into one V5 `SceneMesh` with a shared vertex/index buffer, one bounded material entry per referenced glTF material, and contiguous submesh ranges. Missing UVs become zero. `baseColorFactor` remains linear. A material may also use an embedded PNG or JPEG `baseColorTexture` stored in a buffer view; ImageIO converts its opaque pixels to RGBA8 sRGB. Texture coordinates must use set 0 and an explicit sampler compatible with the current renderer (linear filtering, clamp-to-edge). The optional `metallicRoughnessTexture` accepts an embedded 8-bit RGB or opaque RGBA PNG. Green is linear roughness and blue is linear metalness. The renderer multiplies each sample by its material factor. A material may also use an embedded tangent-space PNG `normalTexture` with `scale` omitted or exactly 1. Use an 8-bit RGB or opaque RGBA PNG with blue at least 128 and authored float `TANGENT` VEC4 plus `TEXCOORD_0` on each normal mapped primitive. V5 validates the unit tangent, perpendicular normal and consistent handedness within each mapped triangle. Unmapped primitives without an authored tangent receive an unused orthogonal tangent to fill the shared V5 vertex layout. All textures on a material using a metallic–roughness or normal map must specify trilinear minification (9987), linear magnification, and clamp-to-edge in both axes. Base-color-only materials retain linear filtering without mips. Each image dimension is limited to 256 pixels and all decoded images share a 384 KiB budget. One image cannot serve as both color and linear data.

Inputs are capped at 2 MiB, the declared buffer at 1 MiB, buffer-view and accessor tables at 128 each, JSON nesting depth at 16, structural tokens at 100,000, decoded images at 384 KiB total, and output at the 768 KiB runtime pack limit. GLB validates its declared total size, version, chunk order/types/alignment, and zero-only BIN padding of at most three bytes. Only explicitly listed object keys are accepted. External buffers or images, non-embedded image URIs, transparent texels, unsupported sampler modes, normal map scales other than 1, transforms, extra scenes or nodes, alpha blending, skins, animation, morph targets, sparse accessors, extensions, unsupported attributes and non-triangle topology are rejected. This compiler does not import arbitrary glTF, preserve all glTF semantics, or establish production asset quality.

    swift run -c release aegis-benchmark --compile-static-gltf "/path/to/prop.gltf" "/path/to/prop.mesh.json"
    swift run -c release aegis-benchmark --compile-static-glb "/path/to/prop.glb" "/path/to/prop.mesh.json"

The command reads only a bounded regular file without following a symlink and creates a new output without overwriting an existing file. The V5 intermediate is validated again by `StaticMeshPack.decode`. A consumer loads that single mesh with `StaticMeshPack.read(from:)` or `decode(_:)`, then passes it as `decoration:` to `StreetRenderer`, `NativeStreetApp.run`, or `probeWindow`. A two-material V5 mesh remains one renderer input; materials are selected by its submesh table. Synthetic regressions check deterministic JSON/GLB parity and exact decoded sRGB pixels. Metal tests cover untextured rendering, base-color command encoding, and matched readbacks that vary imported roughness, metalness and normal-map handedness when a device is available; no-device environments skip those checks. The compiler does not generate tangents for normal mapped primitives. No production vehicle/building asset or complete artist export pipeline is included.

## Binary runtime encoding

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
| Materials | Each starts with material ID, flags, and linear RGB. Flag bits 0–3 enable scalar metallic/roughness, sRGB base color, linear metallic–roughness, and linear normal, respectively. The enabled payloads appear in bit order. Factors are two floats. Maps are width, height and tightly packed RGBA8. |

The binary pack inherits the 768 KiB file budget and the renderer's existing mesh and map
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
