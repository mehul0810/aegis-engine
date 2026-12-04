# Headless scene preflight

The standalone [`aegis-scene` command](../../Examples/ScenePreflight/README.md) checks a scene
document and the game-owned mesh packs it references without creating a Metal device or opening a
window. It calls `SceneDocument.decode(_:)` for the bounded scene contract and
`SceneMeshAssetCatalog.load(for:)` for the same mesh decoding used by a consuming game. The scene
contains opaque mesh IDs only; local paths live in a separate game-owned manifest.

Run it from an AEGIS checkout:

```sh
swift run --package-path Examples/ScenePreflight aegis-scene validate \
  --scene Game/Scenes/district.json \
  --manifest Game/Assets/scene-assets.v1.json
```

`inspect` is an alias for `validate`. Text output is the default. Add `--format json` for a sorted
JSON report that includes the command, status, scene path, view IDs, instance count, referenced mesh
IDs, resolved asset counts, and diagnostics. Exit status is `0` when the scene and all referenced
mesh packs are valid, `1` when input data is invalid, and `2` for command-line usage errors.

## Asset manifest v1

The manifest is a UTF-8 JSON file with this shape:

```json
{
  "schemaVersion": 1,
  "assets": [
    { "meshIdentifier": 9, "path": "meshes/9.mesh.json" },
    { "meshIdentifier": 42, "path": "meshes/42.mesh.json" }
  ]
}
```

Each positive `meshIdentifier` must be unique. `path` is relative to the manifest's directory;
absolute paths, empty components, `.` and `..` components, backslashes, paths over 1 KiB, and paths
with more than 32 components are rejected. Symbolic links in an asset path are rejected. Referenced
files are opened one component at a time relative to the manifest directory, with no-follow checks,
then copied into a private temporary directory before the existing bounded asset catalog loads them.
Only mesh IDs referenced by the scene are opened, so a game may keep unrelated assets in the same
manifest. Temporary copies are removed when the command exits.

The manifest is limited to 256 KiB and 1,024 entries. The existing catalog defaults limit one
validation to 128 unique meshes, 64 MiB of source packs, and 128 MiB of decoded logical mesh data.
Each pack also keeps the existing `StaticMeshPack` input and decode bounds. These are per-check
budgets; they do not set a world-size limit.

## Diagnostics

JSON diagnostics use stable `code` values and include `severity`, `scene`, optional `view`,
`instance`, and `asset` identifiers, plus `sourceField` and a human-readable `message`. For example,
a missing mesh mapping points back to the first referencing instance:

```json
{
  "severity": "error",
  "code": "asset.missing",
  "scene": "Game/Scenes/district.json",
  "view": 17,
  "instance": 102,
  "asset": 42,
  "sourceField": "instances[1].meshIdentifier",
  "message": "The scene references mesh 42, but the asset manifest has no mapping for it."
}
```

Scene decoder errors are reported with stable `scene.*` codes. The current `SceneDocument` API
collapses several semantic field failures into `invalidScene`; preflight checks those same bounded
fields against the public render constructors to identify the affected view, instance, and source
field. Malformed JSON reports the decoder's field path when it can determine one. Asset and manifest
diagnostics identify the affected manifest entry or scene instance when that information is
available. The command performs validation only; it does not submit a rendered frame or reload a
running game.
