# Headless scene preflight

This standalone example package provides the `aegis-scene` authoring command. It depends only on
the public `AegisCore` and `AegisAssets` products, so validation does not create a Metal device or
open a game window.

From the AEGIS checkout, run:

```sh
swift run --package-path Examples/ScenePreflight aegis-scene validate \
  --scene /path/to/game/scene.json \
  --manifest /path/to/game/scene-assets.v1.json
```

Use `inspect` as an alias for the same check, or append `--format json` for machine-readable output.
See [scene preflight](../../Documentation/development/scene-preflight.md) for the manifest format,
bounds, diagnostic fields, and exit codes.
