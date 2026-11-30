# ADR 0045 — Binary encoding for validated static meshes

The static import flow writes V5 JSON, which serializes positions and material data as text,
including Base64 for images. Keep V1–V5 readable for compatibility and offer a compact
binary encoding of the same validated runtime model. A production container with shared
payloads or streaming would require distinct resource ownership and load budgets.

The compiler exposes `--binary` for glTF and GLB. It reuses the existing importer and V5
validation before writing a versioned little-endian pack with fixed geometry rows and raw
RGBA8 material maps. `StaticMeshPack` recognizes the signature on its existing read and
decode paths. No GPU code parses the file, and no compressed data, executable data, external
references, or format-specific Swift struct layout are present. See the
[wire layout](../development/static-mesh.md#binary-runtime-encoding).

Keep the 768 KiB whole-file budget, and check section counts and minimum file length before
allocating geometry. Check texture dimensions and available bytes before copying pixels.
Reject unsupported versions, extra bytes, invalid references and invalid mesh data.
JSON remains the compiler default so existing consumers can keep their formats.

Tests cover deterministic equivalent container output, all current material channels,
ordinary malformed and oversized input, and an actual Metal frame byte comparison against
the equivalent V5 normal-mapped asset. The CLI's fixed two-material base-color fixture is
506 bytes in binary and 859 bytes as V5 JSON. The binary export still inherits the intermediate
V5 compiler limits and its current image import budget. Reconsider pack design when production
assets require shared image ownership, a section directory, independent streaming, or mapped
GPU-ready data. Do not infer decode throughput from file size.
