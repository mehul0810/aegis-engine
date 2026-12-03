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

## Fixture and remaining scope

`Tests/Fixtures/AssetManifestV1` contains original synthetic street-corner
geometry with two material ranges and no third-party content. The CI regression
compiles it twice into separate clean output directories, compares every output
byte, verifies source and pack hashes and byte counts, and checks that an
external-resource input fails without publishing partial output. It also
checks source FIFO rejection, malformed nesting and Unicode, stale hashes,
overwrite protection, and a destination-creation collision at publication.

This slice does not compile Blender files, GLB, interiors, rigs, or separate
game content; generate LODs or mip chains; deduplicate materials across assets;
or measure GPU upload and resident memory on hardware. Binary pack output,
broader fixtures, pinned-consumer loading, and representative package and upload
measurements remain future qualification work. A synthetic pack's size and
compiler invocation time are regression evidence only, not production asset or
hardware performance measurements.
