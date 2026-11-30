# ADR 0063 — Bounded binary static-mesh runtime pack

## Problem

The existing V1–V5 static-mesh documents are validated JSON. The format is useful for inspectable fixtures and offline compiler output, but embeds textures as Base64 and requires general-purpose JSON decoding when a game loads the mesh. The reusable-assets gate needs explicit runtime layout, ownership of each material's images, backward compatibility, and predictable per-asset limits.

## Decision

Add an experimental, versioned little-endian `AEGISMSH` container for one immutable `SceneMesh`. Keep V1–V5 JSON readable and route both forms through `StaticMeshPack.decode(_:)` and `read(from:)`. The offline glTF and GLB compiler may emit either the existing V5 JSON form or the new binary form.

Binary Container V1 uses a 32-byte header, a fixed six-entry 20-byte section directory, and fixed records for vertices, indices, materials, submeshes, image metadata, and raw RGBA8 bytes. The directory has canonical section order, exact counts and record sizes, 8-byte-aligned offsets, and zero-only padding. Tangent mode flags represent no tangents, tangents on every vertex, or per-vertex presence; the latter uses the otherwise invalid zero handedness value as an absent marker and must encode at least one present and one absent frame. The header's CRC-32 covers the directory and payload to detect accidental corruption; it is not a signature or authentication mechanism.

Each mesh owns its material table and its image records. Materials reference image records by bounded UInt16 table index; the `0xFFFF` sentinel means absent. This makes ownership explicit within one mesh while avoiding a global material registry before a consumer needs one. The container remains capped at 1 MiB, with at most 4,096 vertices, 12,288 indices, 16 materials, 64 submeshes, 48 images, 384 KiB aggregate sRGB base color, and 384 KiB aggregate linear material/normal data. Image dimensions remain limited to 256, and the runtime format stores decoded RGBA8 without compression or decompression.

## Alternatives considered

- Continue loading V5 JSON at runtime. It stays inspectable but retains Base64 expansion and JSON parsing on the runtime path.
- Adopt a general external asset container now. No existing dependency has been evaluated against AEGIS's Apple Silicon performance, license, security, and lifecycle constraints; it would expand scope before a second consumer exists.
- Add compression, multi-mesh scenes, global materials, streaming, and provenance in the first container. Those features have no accepted runtime owner or measurements yet and would make the first parser harder to validate.

## Consequences

- V1–V5 JSON consumers keep their existing behavior; the binary container uses an independent version number.
- The decoder validates fixed section types, bounds, offsets, image ownership, aggregate image budgets before copying image payloads, tangent-presence modes, and `SceneMesh` invariants before the renderer sees the result.
- A CRC helps detect file damage but cannot establish provenance, authorship, or trust. Packages must still come from a trusted build or distribution path.
- The codec converts its bounded input to CPU arrays before constructing `SceneMesh`. No package-size, load-time, upload-time, residency, or frame-time gain is assumed until measured.
- One file contains one mesh. Shared texture resources, multiple assets per package, compression, LODs, animation, incremental dependency tracking, and provenance remain future design decisions.

## Validation

The test suite covers deterministic full material/map round-trips, mixed optional tangent round-trips, V1–V4 JSON conversion, V5 compiler output, checksum/header/directory corruption, aggregate image-budget rejection before image copying, and a binary file larger than the JSON limit. A glTF/GLB compiler regression verifies its binary output decodes to the same `SceneMesh` as V5 JSON. `swift test --disable-sandbox` passed; Metal-only renderer readbacks were skipped because no Metal device was available to the test process. `swift build --disable-sandbox -c release`, the eight capability checks, capability JSON parsing, `git diff --check`, and a release CLI conversion smoke from legacy V1 JSON to the `AEGISMSH` signature also passed.

The matched CPU-only report uses one synthetic 1,024-vertex / 1,922-triangle mesh and one 128×128 base-color plus one 128×128 linear map. Three isolated release invocations after parser hardening on an M1 Max measured a 314,647-byte JSON file and a 191,992-byte binary file. JSON decode p50/p95 ranged 7.322–8.247 / 9.725–12.730 ms; binary decode ranged 0.633–0.739 / 1.176–2.027 ms. Binary median decode was about 11× faster in these runs, while the timings varied across invocations. This is a synthetic loader comparison, not a production asset baseline or a GPU upload/render measurement.

The native visual acceptance gate remains a cleared representative asset loaded through the visible sample, with close and grazing material views plus measured GPU upload and texture residency on Apple Silicon.
