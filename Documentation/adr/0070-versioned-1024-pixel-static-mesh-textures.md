# ADR 0070 — Versioned 1,024-pixel static-mesh textures

## Problem

The original `SceneMesh` and binary container limits cap every map at 256 pixels. That is a useful fixture budget but too small for a detailed material authoring path. Raising the existing binary V1 caps in place would make old readers accept or allocate data they were never designed to handle. Raising the JSON limits would also increase the legacy Base64 decode surface and change its established contract.

## Decision

Raise the in-memory `SceneMesh` per-image dimension bound to 1,024 pixels and add binary container V2 using the existing 32-byte header, six-section directory, fixed records, raw RGBA8 payloads, and CRC-32. V2 allows a 16 MiB file, at most 4 MiB of aggregate base-color pixels and 8 MiB of aggregate linear material/normal pixels. It retains the existing geometry, material, submesh, and image-count limits. The decoder continues to accept V1 with its original 1 MiB file, 256-pixel dimension, and 384 KiB per image category limits.

Keep JSON V1–V5 at 768 KiB and 256-pixel dimensions. The bounded file reader inspects the signature and version before reading the body so it applies the JSON or version-specific binary limit before allocating the complete file. The offline glTF/GLB compiler accepts at most 24 MiB of source, caps its embedded buffer at 16 MiB, and applies the V2 aggregate decoded-image limits. Direct binary compilation can emit 1,024-pixel maps; JSON compilation keeps the previous image-size contract. The renderer continues to account for texture mip bytes against its existing 256 MiB standard logical-resource limit.

## Alternatives considered

- Increase V1's limits in place. Old readers would reject the new version inconsistently or risk allocating under obsolete assumptions.
- Increase the JSON limits. Base64 expansion would make normal texture sets difficult to fit and would increase the legacy runtime parser's input surface.
- Add compressed textures, a package/archive format, or a general streaming asset database. Those need separate decompression, provenance, residency, and lifetime decisions and are outside this bounded material-capacity step.
- Keep 256-pixel maps until a complete artist pipeline exists. This leaves a concrete asset-resolution constraint in the current renderer path without improving the parser or residency architecture.

## Consequences

- Existing JSON files and binary V1 files retain their bounds and remain readable.
- New binary packages can carry one 1,024-pixel map and up to the explicitly budgeted aggregate pixel totals without image decompression at runtime.
- Each 1,024×1,024 RGBA8 map needs 4 MiB before mip levels. The renderer's existing logical resource accounting includes mip bytes and rejects a mesh set that exceeds its configured budget.
- Base-color storage remains sRGB RGBA8; metallic–roughness and normal storage remain linear RGBA8. Texture compression, streaming, LODs, cross-mesh sharing, and authored production assets are still absent.
- The larger model and compiler limits raise bounded CPU and GPU memory demands. Import duration, mip-generation cost, physical texture residency, and representative visual quality require separate measurement; 1,024 pixels does not imply AAA asset quality.

## Validation

`swift test --disable-sandbox -debug-info-format none --build-path <temporary>` passed both XCTest bundles: 111 rendering/asset tests with 12 Metal-dependent skips and 105 core tests, with zero failures. This includes a binary V2 round-trip at the full 4 MiB base-color and 8 MiB linear-map budgets, a 1,024×1,024 PNG import into binary, rejection by the legacy JSON serializer, binary V1 compatibility, JSON's retained 256-pixel limit, file-reader size caps, and 1,024-pixel mip-chain accounting. `swift build -c release --disable-sandbox -debug-info-format none --build-path <temporary>` completed using an isolated temporary build directory; the debug-info override avoids an Xcode 27 dSYM permission error in the default build directory. Both changed Metal shader sources, `Street.metal` and `StreetMotion.metal`, compiled to AIR and linked into a Metal library using the installed Metal Toolchain 27.1.

The release CPU format report measured the synthetic 1,024-vertex / 1,922-triangle / 128×128 two-map JSON and binary fixtures at 314,647 and 191,992 bytes. In one run, JSON decode p50/p95 was 5.760/5.947 ms and binary V2 decode was 0.521/0.538 ms. A separate 4,255,208-byte V2 pack with one 1,024×1,024 RGBA8 base-color map decoded at p50/p95 10.824/11.019 ms after eight warmups and across 80 serial samples. These CPU-only synthetic results are not an authored-asset, import-pipeline, or frame-time baseline.

The Metal material benchmark returned `unavailable`, and 12 Metal-dependent tests skipped because `MTLCreateSystemDefaultDevice()` returned nil. GPU upload, residency, mip-generation time on hardware, visible sample behavior, 4K, and thermal performance remain unverified. A formal Codex Security diff scan did not launch: after setup accepted the current working-tree snapshot, the scan launcher rejected it with a Git-worktree error. The bounded reader, decoder, and compiler paths were reviewed locally; this is not a formal scan result.
