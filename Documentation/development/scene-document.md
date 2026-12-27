# Data-only scene documents

`AegisCore` provides an experimental version 1 JSON source format for static scenes. [`SceneDocument.decode(_:)`](../../Sources/Core/SceneDocument.swift) validates the input and converts it into the existing renderer-neutral `RenderSceneSnapshot` contract. `SceneDocument.decodeWithDiagnostics(_:)` uses that same bounded path and also reports stable source fields and scene/view/instance context for authoring tools. A consuming game can use the mesh IDs in each instance to resolve its own asset catalog.

The schema is demonstrated by [`scene-v1.json`](../../Examples/SceneDocumentConsumer/scene-v1.json). Its root has three fields:

| Field | Purpose |
| --- | --- |
| `schemaVersion` | Must be `1`. Unknown versions fail with `unsupportedVersion`. |
| `views` | One through sixteen cameras, projection settings, world origins, local offset budgets, visibility masks, and optional directional key lights. |
| `instances` | Zero through 4,096 static poses with nonzero game-owned instance, entity, and mesh identifiers. |

Positions and origins are three finite values in metres. Camera and instance orientations use the `orientationXYZW` key and normalized-on-load `[x, y, z, w]` quaternions. Instance scale uses the same finite, nonzero bounds as `SceneRenderPose`. The game selects each view's `worldOriginMeters` and `maximumAxisOffsetMeters`; the file format imposes no engine-wide world extent. Visible instances must fit every view whose visibility mask selects them.

The decoder accepts UTF-8 JSON, including a UTF-8 byte-order mark, and rejects raw NUL bytes and invalid UTF-8 before structural scanning. Before `JSONDecoder` runs, a bounded structural scan rejects files over 4 MiB, nesting deeper than eight containers, arrays wider than 4,096 elements, objects with more than 32 members, or more than 100,000 aggregate array elements and object members. Custom decoding then enforces the exact view, instance, and fixed-vector lengths before allocating their Swift arrays. The decoder also rejects invalid vectors and projections, zero identifiers, duplicate render identifiers, excessive view or instance counts, and snapshots above the 16 MiB logical-element budget. JSON is data only: the document cannot name asset paths or URLs, invoke code, or add game rules. The `AegisCore` API accepts `Data`; loading files and resolving mesh assets remains under the consuming game's explicit policy.

## Resolve game-owned mesh assets

`AegisAssets.SceneMeshAssetCatalog` loads only the unique mesh identifiers referenced by a document. The game supplies a closure that maps each opaque ID to a local `URL`; the scene file contains no paths. The catalog opens the final file entry without following a symlink, checks the opened descriptor as a regular file, limits each pack through `StaticMeshPack`, applies the remaining aggregate source-byte budget before materializing each pack, and returns assets in identifier order. It also reports the sum of each retained mesh's current-architecture logical element strides and decoded texture pixel bytes, excluding unused array capacity, allocator overhead, temporary decode storage, and GPU resources. This is not a cross-platform serialized-size metric. The standard catalog budget caps that logical payload at 128 MiB; the configurable hard limit is 1 GiB. The logical budget is checked after decoding each individually bounded pack, so a rejected pack can briefly occupy memory during decoding. Missing, unreadable, malformed, oversized, or over-budget inputs fail before the catalog is returned. The game's resolver remains responsible for any desired path containment or ancestor-directory symlink policy.

The [candidate consumer](../../Examples/SceneDocumentConsumer/main.swift) maps its bundled mesh ID to a URL in game code, loads the pack, adapts it to AegisMetal's `SceneRenderMesh` input type, and submits the loaded snapshot through `SceneSnapshotRenderer`. On a Metal-capable host it copies the same-frame result into a shared buffer and checks that geometry pixels were written. The integration report includes command completion, submission and draw counts, output checksum, and render-target allocation. It uses a tiny triangle fixture and does not judge graphics quality. The same executable runs a game-owned segment lifecycle fixture: on each segment entry it decodes a bundled `SceneDocument` template and loads its referenced mesh with `SceneMeshAssetCatalog`, then retains or releases the decoded record as the active window changes. It visits eight checkpoints over a virtual billion-segment, 128 m grid; each snapshot has at most three adjacent instances and uses the selected view origin. Per-sector source bytes are capped at 64 KiB and logical scene-plus-mesh payload at 1 MiB, with aggregate active-window limits of 192 KiB source and 3 MiB logical payload. A candidate run loaded and released 12 records and reported peaks of 3,336 source bytes and 2,394 logical payload bytes. This is synchronous bundled-fixture evidence; it does not define a sector archive, asynchronous streaming, a residency manager, physical memory use, collision/navigation continuity, or continuous traversal. Add `--require-metal` to `Scripts/run-clean-room-candidate.py` when local GPU frame completion is required; the default CI smoke can still report an unavailable Metal device without failing scene or world-policy checks.

## Headless authoring preflight

The root SwiftPM package provides `aegis-scene`. Inspection, validation and edits use `AegisCore` and `AegisAssets` without creating a GPU device. Only `preview-v1` initializes the linked `AegisMetal` renderer. Build and run it from an AEGIS checkout:

```sh
swift build -c release
.build/release/aegis-scene inspect ./Scenes/scene-v1.json
.build/release/aegis-scene validate ./Scenes/scene-v1.json --assets ./Scenes/assets-v1.json
.build/release/aegis-scene validate ./Scenes/scene-v1.json --assets ./Scenes/assets-v1.json --format json
```

`inspect` decodes the scene through the same bounded `SceneDocument.decodeWithDiagnostics(_:)` path and reports view identifiers, instance/entity/mesh identifiers, and the views selected by each instance's visibility mask. `validate` also loads each unique referenced mesh through `SceneMeshAssetCatalog` and its standard catalog budgets.

The validation manifest is a separate, game-owned file with schema version 1:

```json
{
  "schemaVersion": 1,
  "assets": [
    {"meshIdentifier": 9, "path": "Meshes/9.json"},
    {"meshIdentifier": 12, "path": "Meshes/12.json"}
  ]
}
```

Use UTF-8 JSON for the V1 asset manifest. An initial UTF-8 BOM is allowed. The reader rejects ambiguous object keys, raw NUL bytes and alternate encodings before resolving assets. Each mesh identifier must be unique and nonzero. Paths are non-empty relative paths interpreted from the manifest's directory; dot segments, absolute paths, backslashes, and symlink components are rejected. The command opens the manifest directory once and resolves each asset component relative to that pinned directory descriptor, so changing an ancestor symlink cannot redirect a later asset open outside the selected directory. The scene document remains data-only and never supplies paths. Runtime games can keep their own resolver closure and policy; this manifest format is only the local preflight command's input.

Human output is the default. Both output formats include stable diagnostic codes and a `sourceField` path such as `instances[1].meshIdentifier`; scene diagnostics identify affected view and instance records when known, and asset diagnostics include the selected manifest field and referenced scene record. JSON output follows a versioned report schema. `inspect` exits 0 for a decoded scene. `validate` exits 0 when the scene and referenced asset packs load, 1 for invalid input, and 2 for command usage errors. Run `python3 Scripts/test-scene-authoring-cli.py .build/release/aegis-scene` for a synthetic two-view, two-mesh caller-path regression, including invalid view/instance fields, missing assets, and unsafe manifest paths.

An earlier 2026-11-30 `python3 Scripts/run-clean-room-candidate.py --disable-swiftpm-sandbox --require-metal` run completed on an Apple M1 Max. The candidate read back a 320×180 frame with one submitted instance, one draw call, 1,485 geometry pixels, 507,904 allocated target bytes, and checksum `0bd9dbb6b9d56cf5`. The current checkout's CPU-capable candidate run passed the route, asset load, and synthetic world checks, but its process reported no Metal device, so its GPU frame was skipped. The earlier image result proves the experimental JSON-to-pack-to-Metal path for that fixture on one device; it does not establish a material workflow or rendered quality.

Version 1 is static. It sets previous and current camera and instance poses to the same value, which supports initial scene loading but not animation, streaming, scene editing, hierarchy, physics, or material authoring. Source and logical payload budgets do not measure physical memory or peak decoder usage. Asset residency, asynchronous streaming, GPU allocation limits, and rendered visual quality remain separate gates.

Run the candidate consumer through `python3 Scripts/run-clean-room-candidate.py`. That check builds a disposable external SwiftPM package against the current checkout and loads the bundled example into a `RenderSceneSnapshot`. It is an integration smoke, not a stable SDK, a production game template, an independent-agent trial, or a graphics-quality result.

## Offline instance edits

`aegis-scene edit-v1 SCENE --assets MANIFEST` accepts one to eight
operations. Each `--set INSTANCE ENTITY MESH X Y Z` replaces the entity
binding, material-bearing mesh variant and absolute position in metres.
`--undo` restores the last accepted scene in this invocation. The game
provides catalog variants, for example identical geometry in two different
linear colors. Switching mesh IDs may also change geometry. There is no
in-place mutation of a shared pack or live runtime object.

Keep the scene, manifest and assets immutable for the invocation. The CLI
validates the source and each step through the existing catalog before
writing one final scene to stdout. Redirect to a fresh disposable file and
promote it only after success. Never redirect over an input. Retain the
original for rollback. Failed edits return nonzero with diagnostics on
stderr. Undo keeps at most eight prior source buffers of 4 MiB each, plus
the current buffer. Decoded assets are scoped to each validation. Input is
ordinary v1 JSON with unique field names. Serialization may change spacing
and numeric spelling. An undo to the initial state returns its exact bytes.

On the two-view, two-instance fixture require byte-repeatable output,
precise preservation of untouched identifiers and masks, exact undo,
one remaining referenced variant after reassignment, and no output on a
failed step. Set a 2 s wall limit and 128 MiB peak RSS for the example edit
on the reference Mac before measuring.

Use `aegis-scene color-v1 MESH R G B` to author a new V1 mesh with
three linear channels in [0,1]. Both packs must pass StaticMeshPack
decoding within 768 KiB. Store stdout as a fresh catalog variant and bind
it with `--set`. Undo releases the binding, while the owner retains the
source files. The test uses `--measure` to enforce the reference limits
with the cumulative maximum across child commands as an upper bound.

On Apple M1 Max, macOS 27.0.1, the release CLI regression with
`--measure` took 9.86 ms for the edit, with child RSS bounded above by
9,912,320 bytes. The CLI edits source offline.

### Runtime check of authored variants

The follow-up used a disposable SwiftPM consumer of the engine at
`9ab696f7ec441ef6ae0c8e97904e1a957f40b1f3` with the release CLI from
`821e5cb57eee2118dc8b30cc5d83400cdc0f6cf0`. Sources, Tools and Examples
match between these revisions. Use the original scene and mesh from
Examples/SceneDocumentConsumer. Bind mesh 9 to the original and mesh 12
to the output of `color-v1 mesh-9.json 0.9 0.08 0.1`. Run the following
operations on the initial document with both mappings in the manifest.

| State | Operations after edit-v1 SCENE --assets MANIFEST |
| --- | --- |
| Color | `--set 3 7 12 1000000000000 0 999999999997` |
| Move | Append `--set 3 17 12 999999999999 0 999999999997` |
| Undo | Append `--undo --undo` to the move sequence |

In one process the example's snapshot capture functions rendered each
state into one 320 × 180 sRGB target set. Each renderer had a 4 MiB
budget and the shared targets a separate 4 MiB budget. Keep the original
and moved renderers alive while attempting to load the moved document
with a resolver that returns nil for mesh 12. Require a missing asset
error and unchanged readbacks from both renderers. Require the undo
document to match the original file and image exactly. Release the
renderers and targets and check weak references and the target ledger.

The two edits changed 1,485 and 2,970 pixels respectively against a
500-pixel minimum. Rejection and undo preserved the expected frames,
both weak renderer references cleared and zero target bytes remained
reserved. Runtime took 0.75 s with peak RSS of 24,838,144 bytes against
5 s and 256 MiB limits. This tests separate renderer instances for
authored states of one triangle. In-place live editing, GUI behavior
and independent game validation remain outside the result.

## Compose a local hierarchy into a scene

Use the release CLI to append static copies without writing Swift. Supply a
local V1 template, a destination V1 document and the destination mesh
manifest. Both documents must decode independently with unique JSON object keys. Only the destination
views survive. They must accommodate the combined instances.

```sh
.build/release/aegis-scene compose-v1 local.json --into scene.json \
  --assets assets.json --seed 42 --parent 3 4 \
  --copy 1 0 0 0 0 0 0 0 1 1 \
  --copy 2 0 5 0 0 0 0 0 1 1 --mesh 3 12 --pose 4 0 3 -4 0 1 0 0 1 \
  > candidate.json &&
.build/release/aegis-scene validate candidate.json --assets assets.json
```

Here node 3 is a child of 4. The second copy switches node 3 to mesh 12,
lifts its parent and rotates it half a turn around Y. Replace the IDs
and positions with those in your inputs. Keep the destination and
candidate paths distinct because shell redirection truncates its target.

- Give all `--parent CHILD PARENT` links before the first copy.
  Use each child once. Omit links for roots.
- Each `--copy ID JITTER_CM POSE` starts a new group. IDs are unique
  nonzero UInt32 values. Jitter is a UInt16 radius in centimetres per
  horizontal axis. The seed is UInt64.
- Within that group use `--mesh NODE MESH` and `--pose NODE POSE` at
  most once each per node. Each pose is XYZ metres, quaternion XYZW and
  one uniform scale. The copy pose is world-space and overrides are local.
- The [existing prefab limits](scene-prefabs.md) apply. The CLI accepts
  1–256 copies, up to 4,096 arguments including the command, and up to
  64 UTF-8 bytes per number. The combined document must fit V1 limits.
  Copy IDs share the destination identity space. Avoid existing entity
  and instance IDs. All resulting mesh references must resolve.

The command generates once without a cache. Record the input file
hashes, CLI revision and arguments separately for reproducibility. It
preserves destination order, appends copies sorted by ID, checks the
serialized result and validates assets before emitting V1 JSON to stdout.
A rejected recipe exits 2 with a diagnostic on stderr and no scene.
Retry from the original destination. Run
`python3 Scripts/test-scene-authoring-cli.py .build/release/aegis-scene --measure`
on the reference Mac for the two-view, 64-copy case at 10¹² metres.
The process budget is two seconds and 128 MiB cumulative child peak RSS.

## Attach one prefab to another

Use `assemble-v1` to attach a second local template to a node of the
first. In this example the destination view is near 10¹² metres. The
fixture at copy 1 follows node 3 of copy 10, even when the child copy
is listed first. Node 5 uses the destination's mesh 12.

```sh
aegis-scene assemble-v1 scene.json --assets assets.json --revision 23 \
  --template 31 7 tower.json --parent 3 4 \
  --template 32 9 marker.json \
  --copy 1 32 0.25 0 1 0 0 0 1 1 --attach 10 3 --mesh 5 12 \
  --copy 10 31 999999999999 1 1000000000000 0 0 1 0 2 \
  --pose 3 1 0.5 0 0 0 0 1 1 > assembled.json
aegis-scene validate assembled.json --assets assets.json
```

- Place all `--template ID REVISION FILE` groups before the copies.
  Each template's `--parent` links are local. Supply up to 64 distinct
  templates, at most 4 MiB in total, and place each at least once. Only
  CLI arguments supply template paths. Use nonzero UInt64 template IDs,
  template revisions and source revision.
- Start a copy with `--copy ID TEMPLATE POSE`. An optional
  `--attach PARENT_COPY NODE` immediately after the pose makes the pose
  local to that instantiated node. Otherwise it is a world anchor.
  Mesh and pose overrides use the same rules as `compose-v1`. There is
  no jitter. Depth is at most 64 copies including the root. Cycles and
  unresolved anchors fail. The same argument, copy and combined V1
  limits apply. Keep redirected output separate from every input.
- The manifest must have unique JSON object keys, including when escaped.
  The CLI splits relative paths at filesystem slash bytes before checking
  path components and opening nested files.
- Each original template mesh must have a manifest entry, even if
  overridden. The standard validator loads the assets used by the final
  scene. It preserves the base views and instances and appends copies in
  deterministic parent-first order. Successful stderr includes the
  [hierarchy digest](prefab-hierarchy.md) of generated instances and
  source revision. Preserve template and mesh hashes separately. The flat
  output contains no live links, so rebuild from the original files.

## Inspect an authored view as a PNG

`preview-v1` consumes the exact V1 document and mesh catalog loaded by the
validator. Use an ID from `inspect`, then provide the desired pixel width
and height in that order. For example, from the checkout with a new
scratch directory and a built release CLI:

```sh
scratch=$(mktemp -d) || exit 1
cp Examples/SceneDocumentConsumer/mesh-9.json "$scratch/"
printf '%s\n' '{"schemaVersion":1,"assets":[{"meshIdentifier":9,"path":"mesh-9.json"}]}' > "$scratch/assets.json"
.build/release/aegis-scene preview-v1 Examples/SceneDocumentConsumer/scene-v1.json \
  --assets "$scratch/assets.json" --view 1 320 180 > "$scratch/frame.png" &&
swift Scripts/compare-route-png.swift --inspect 320 180 "$scratch" frame.png
```

The CLI writes a single opaque sRGB PNG to stdout and reports the
offscreen view, size, submitted instances and draw count on stderr.
An invalid request or render failure exits 2 before writing image bytes.
Always redirect to a new file. A shell truncates an existing file before
starting the command. Preserve the last accepted image until the new one
decodes successfully. Compare decoded pixels on the same device and
configuration. PNG metadata and compression can vary.

- Requires a Metal device and the matching AegisMetal resource bundle.
  No window, screen recording or system capture permission is involved.
- Both dimensions must be 64–3840 pixels, with at most 8,294,400 pixels.
  Width must match camera aspect ratio times height within half a pixel.
  The renderer also limits aspect error to the greater of 0.001 and
  0.1% of target aspect. Empty scenes render the clear color.
  No scaling, temporal reconstruction or display presentation occurs.
- The standard catalog budgets apply. A selected visibility mask may
  admit up to two million triangles including repeated instances before
  frustum culling. Allow 4,096 draw calls, 128 MiB of logical renderer
  resources and a separate 128 MiB render target budget. Readback uses
  four bytes per pixel with rows padded to 256 bytes. PNG encoding,
  driver allocations and host data are additional.
- This previews V1 static meshes and authored camera lighting. A valid
  camera may see no geometry. Inspect the image as well as the exit code.
  It does not run gameplay or measure interactive performance.

Run `python3 Scripts/test-scene-authoring-cli.py .build/release/aegis-scene --with-metal`
to check non-aligned readback rows, two cameras, an edit, rejection
and exact decoded pixel recovery.
