# Offline asset manifest v1

The first manifest profile connects one explicitly listed static glTF source to
the existing bounded V5 JSON mesh compiler. It is an offline build description,
not a runtime registry or a promise of general glTF support. The compiler is the
existing `aegis-benchmark` command, so the runtime receives no Python, Blender,
or new package dependency.

Build the executable, then compile a manifest into a new output directory:

```sh
swift build -c release -j 2
python3 Scripts/compile-asset-manifest.py \
  Tests/Fixtures/AssetManifestV1/manifest.v1.json \
  /tmp/aegis-asset-manifest-v1 \
  --compiler .build/release/aegis-benchmark
```

The output directory must not already exist. On success it contains one
`<stable-id>.mesh.json` pack per entry and `compiled-manifest.v1.json`. The
existing Swift importer validates each generated pack with
`StaticMeshPack.decode` before writing it. The compiled manifest records the
input manifest hash, each source and pack hash, provenance, conventions, and
pack byte count. It also records the compiler executable SHA-256 and host OS,
OS release, and machine architecture. It omits timestamps and absolute paths so
repeated compiles of the same inputs with the same compiler and host environment
produce identical bytes. Compiler wall time is printed for inspection but is
not written into the deterministic output. The host fields are a coarse system
identity; image-decoder library versions are not separately recorded, and the
compiler executable must remain unchanged for the duration of a build.

## Version 1 contract

The manifest has a schema version, a fixed compiler profile, exact conversion
conventions, an explicit supported/rejected feature list, an output format, and
one or more asset entries. Each entry supplies a stable lowercase ID, a
manifest-relative `.gltf` path, its expected lowercase SHA-256, and provenance.
Third-party entries must include a license value. That value records the claim
made by the manifest; the tool does not independently verify ownership or
license terms.

The v1 profile uses meters, a right-handed coordinate system with +Y up and +Z
forward, counter-clockwise front faces, sRGB base color, and linear metallic,
roughness, and normal-map data. These fields are fixed by the profile and
rejected if they differ. The importer preserves source vertex values; this
manifest does not request axis or unit conversion.

Supported inputs follow the existing static glTF subset: glTF 2.0 JSON, one
scene, one identity node, one static mesh, indexed triangle primitives, one
embedded buffer, opaque metallic-roughness factors, embedded base-color PNG or
JPEG, embedded metallic-roughness PNG, and embedded normal PNG with authored
tangents. The current importer further bounds geometry, images, and total input
size as documented in [static mesh formats](static-mesh.md).

The profile rejects external resources, multiple scenes or meshes, non-identity
node transforms, skins and animation, non-triangle or unindexed primitives,
transparency, unknown extensions, and unsupported texture formats. The importer
may reject additional unsupported combinations within otherwise listed
features. It reports the stable asset ID, source path, and compiler diagnostic.

The manifest reader limits a manifest to 256 KiB, 32 assets, 24 MiB per source,
64 MiB aggregate source data, and 64 MiB aggregate output. It rejects duplicate
JSON keys, duplicate asset IDs or source paths, source symlinks, stale source
hashes, output paths that already exist, and malformed profile declarations.
Compilation stages outputs beside the destination and publishes the directory
only after all packs and the deterministic compiled manifest have been written.
On macOS, publication uses `renameatx_np` with `RENAME_EXCL` so a destination
created concurrently is never replaced.
The reader also rejects partial or changed files by comparing the opened
descriptor identity, size, modification and change timestamps before and after
reading. Hash-only compiler/driver reads use the same stability check and
reject leaf symlinks. This is a fail-closed file-consistency check, not a
guarantee against a privileged writer manipulating file metadata.

## Blender static export fixture

`Tests/Fixtures/BlenderStaticV1` contains one original synthetic storefront
exported from `Scripts/generate-blender-storefront.py`. The Blender authoring
file is not compiler input: the existing exporter writes a GLB intermediate,
then converts its one embedded binary buffer into a self-contained glTF 2.0
JSON `.gltf` file. Manifest v1 accepts this `.gltf` input and rejects external
resources; it does not read `.blend` or `.glb` files directly.

The generator sets Blender to metric units with a one-meter scene scale, authors
UV set 0 for each face, and exports with `export_yup=True`. The checked-in export
therefore has right-handed Y-up, +Z-forward coordinates. The compiler preserves
its tested 6 × 3 × 0.62 meter bounds, UVs in [0, 1], three opaque metallic-
roughness material base-color factors, and three material submeshes in the V5
pack. `COLOR_0` vertex colors are not supported and fail with a source-specific
compiler diagnostic. The fixture has no texture maps, so it does not test image
decoding, mip generation, upload, or cross-asset material sharing.

The local macOS release phase runs `Scripts/test-blender-static-manifest.py` against the checked-in export.
It builds two clean manifest outputs, compares the pack and identity files byte
for byte, checks the source, manifest, compiler and pack hashes, verifies the
meter/axis, UV and material results, and confirms that `COLOR_0` is rejected
without publishing an output directory. This check uses no Blender runtime.

## Deterministic cooked material identities

The V5 compiler compares complete cooked material values, including decoded
texture dimensions and pixels, and stores an equivalent material once per
compiled mesh. Compact IDs follow source material table order; each submesh maps
its source material index to that canonical ID. This uses the existing V5
material and submesh tables and does not add a manifest or runtime format.

`Tests/Fixtures/AssetMaterialDedupV1` is a small original room corner with a
floor, back wall, and side wall. Its three source materials use two separate
embedded PNG entries with identical pixels: two plaster materials cook
equivalently, while the floor keeps its distinct factors and shares the same
base-color pixels. The compiled pack retains two materials and maps the three
submeshes to `[0, 0, 1]`. `Scripts/test-asset-material-dedup.py` compiles two new
output directories, compares every emitted byte, and checks the stable source,
pack, and material identities.

Deduplication is local to one mesh. The V5 JSON pack has no shared texture table,
so distinct materials that use the same image still carry their texture pixels
in each material record. Cross-asset material sharing, texture atlases, mip
generation, and runtime resource sharing remain outside this slice.

To exercise the current Blender exporter through the manifest compiler on a
host with Blender installed, build the benchmark first and use a new output
directory:

```sh
scratch=$(mktemp -d /tmp/aegis-blender-static.XXXXXX)
python3 Scripts/test-storefront-asset-cook.py \
  --blender /path/to/Blender \
  --benchmark .build/release/aegis-benchmark \
  --output "$scratch/cook"
```

The opt-in run records Blender and generator identity, exports the generated
storefront through embedded glTF JSON, compiles that output twice through the
manifest tool under one stable asset ID, and compares the generated pack and
compiled manifest bytes. It also retains the existing linked-source and
incremental-cook checks. This proves the bounded synthetic path only; it is not
a general artist export workflow or a pinned-game consumer qualification.

`Tests/Fixtures/AssetManifestV1` continues to cover the original synthetic
street corner with two material ranges. No interior, rig, LOD or mip generation,
compression, cross-asset material sharing, pinned-consumer loading, or physical
upload and resident-memory measurement is established here. Binary pack
qualification, broader content and representative package and upload
measurements remain future work. Synthetic pack size and compiler invocation
time are regression evidence only, not production asset or hardware performance
measurements.

## Cook a second geometric detail level

The same source manifest can produce a separate, opt-in
[planar level](static-mesh.md#reduce-interior-panel-fans). Build the full
level first. Choose two new directories and keep both locks.

```sh
python3 Scripts/compile-asset-manifest.py panels/manifest.v1.json cooked/full --compiler .build/release/aegis-benchmark
python3 Scripts/compile-asset-manifest.py panels/manifest.v1.json cooked/reduced --compiler .build/release/aegis-benchmark --planar-lod
```

The option applies to every listed source. If any asset has no supported
reduction, the build refuses the batch before publishing its directory.
Keep that asset at full detail or use a manifest containing only eligible
assets. Input IDs and the manifest schema stay unchanged. The reduced lock
also binds `compiler.geometryProfile` to `planar-fans-v1`. A trusted
`--reuse` lock for a different geometry profile forces a rebuild in either
direction. The unchanged default omits that field. Scope runtime IDs to
each level when co-registering both. The game owns switching thresholds,
streaming and retirement.

## Incremental build contract

The caller can supply `--reuse LOCK SHA256` with a trusted, immutable
compiled-manifest.v1.json from its own previous build on the same host.
Pin its digest separately at publication. A hash supplied by an untrusted
cache is insufficient. Use the same compiler environment and driver
revision. Omit the option for a clean build when those change. Do not use
wrappers with untracked dependencies.

Each output depends on its validated asset ID and embedded source digest,
plus the shared compiler executable, host, profile, conventions, features
and output format. A changed compiler invalidates every output. Source
edits invalidate only the corresponding pack. Provenance is always taken
from the current manifest. No paths from the cache are followed. Invalid
lock digests or damaged candidate packs fail before publication. Retry
without reuse in a new directory. The caller owns both directories.

The regression runs two fixture assets with a private source edit and a
shared compiler identity change. Require exact clean output bytes, 0, 1
and 2 compiler invocations respectively for unchanged, edited and shared
changes, no published output on corruption, and successful clean recovery.
Before measurement set a 5 s wall limit per build and a 128 MiB peak RSS
limit per driver or compiler process on this small fixture. Keep the 32
asset, 64 MiB aggregate input and output limits, plus at most one 1 MiB
reuse lock and one 768 KiB reused pack at a time. This graph covers the
embedded static format only. External resource graphs are unsupported.

The lock records the manifest driver's SHA-256 as an additional compiler
field. Older locks without this field cause a full rebuild. The default
one-binary regression simulates a stale compiler fingerprint. For acceptance
on macOS, use two distinct builds of the actual tool. This enables elapsed
time and peak RSS assertions using the driver's and its children's resource
usage. The consumer of the graph is the command-line tool itself. No
runtime game integration or qualification is claimed.

```sh
swift build --product aegis-benchmark
swift build -c release --product aegis-benchmark
python3 Scripts/test-asset-manifest.py .build/release/aegis-benchmark .build/debug/aegis-benchmark
```

On Apple M1 Max with macOS 27.0.1 (26A434) and Swift 6.4, the two-binary
test above used these SHA-256 identities, with engine source at
`a96be53` plus the incremental build change in this document's commit.

| Input | SHA-256 |
| --- | --- |
| Manifest driver | `85609fb889666e639f775fd3fc0f2e9c841dcc56990ae62086e87d54f6d9ddb8` |
| Release compiler | `7c354633750726dcff89108e7c9fd5e1c5d9e2710dfb6fa9687e6c8be85b4c8c` |
| Debug compiler | `86df8c28a04791a09c4197321e90541e88f6034844b4dc9855bbbf2ac538878d` |

| Operation | Invocations | Wall ms | Driver / compiler peak bytes |
| --- | ---: | ---: | ---: |
| Initial | 2 | 94.98 | 19988480 / 10289152 |
| Unchanged | 0 | 67.92 | 22298624 / 0 |
| Change roughness | 1 | 73.07 | 20070400 / 10272768 |
| Clean edit | 2 | 86.72 | 20217856 / 10321920 |
| Switch compiler | 2 | 100.51 | 20234240 / 10928128 |
| Clean switch | 2 | 97.02 | 19169280 / 10895360 |
| Clean recovery | 2 | 98.85 | 20135936 / 10895360 |

Both comparisons matched every byte. Wrong digest and damaged pack
rejections ran in 57.53 and 57.97 ms with zero compiler calls and no
published output. No RSS sample was collected on those failure paths.

## Bounded authoring process and source capture

Asset cooking retains the resolved manifest directory descriptor and opens
each source component relative to that descriptor without following symlinks.
Each read is capped by both its individual limit and the remaining aggregate
source budget before copying bytes into staging. The existing packaged-phase
runner bounds one compiler invocation to 120 seconds and the combined
diagnostic streams to 64 KiB; its failure/deadline cleanup stops the process
group before the stage is discarded. This is a trusted local compiler boundary,
not a sandbox for arbitrary executables.

The compiled manifest's compiler binding now also records
`phaseRunnerSha256`; reuse requires the same helper, driver, compiler and
coarse host identity. The driver/helper bytes are checked again before
publication, so edits during a cook invalidate the complete stage.
`Scripts/test-asset-cook-bounds.py` supplies negative controls for bounded
source reads, symlink rejection and phase-output refusal cleanup. No
test/build or physical import timing was executed for this draft.
