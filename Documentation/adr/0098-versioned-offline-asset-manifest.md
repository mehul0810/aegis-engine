# ADR 0098: Add a versioned offline asset manifest

Previously numbered 0089. [Record before renumbering](https://github.com/mehul0810/aegis-engine/blob/5ff0bcb3dd9cd96111b6eb93a24837da600dc633/Documentation/adr/0089-versioned-offline-asset-manifest.md).

## Status

Accepted for a bounded first asset-tooling slice. The manifest and importer remain
experimental and are not a stable external SDK.

## Context

AEGIS already has a bounded static glTF compiler and V5 mesh pack, but no
versioned manifest that records source identity, conventions, provenance, and
reproducible outputs. Runtime residency and broad Blender-to-game qualification
are separate work.

## Decision

Add manifest profile `aegis-static-gltf-v1` as a Python standard-library
orchestrator around the existing `aegis-benchmark --compile-static-gltf`
command. The profile fixes units, coordinates, color-data conventions,
supported and rejected source features, and V5 JSON output. Entries require a
stable ID, a bounded manifest-relative `.gltf` source, an expected source
SHA-256, and provenance. Third-party entries must state a license.

The compiler hashes the manifest, source files, and validated output packs,
records pack byte counts and compiler executable/host identity, and excludes
volatile times and paths from its output manifest. Reproducibility is scoped to
repeated runs using the same compiler executable and host environment. It stages
the whole result in a sibling temporary directory, refuses existing destination
paths, and publishes with macOS `renameatx_np(RENAME_EXCL)` only after all
entries compile. The tool checks the compiler hash again before publication;
image-decoder library versions are not individually recorded. The Swift runtime
has no new dependency.

## Consequences and limits

The original synthetic street-corner fixture demonstrates the manifest and
existing one-mesh static importer path. It does not demonstrate Blender
interoperability, multiple asset classes, LOD or mip generation, cross-asset
material sharing, a pinned game consumer, or GPU upload and residency
performance. The tool's provenance fields record author assertions and do not
verify rights. The manifest profile remains tied to the existing bounded
importer and pack limits.

CI exercises two clean compilations, byte-for-byte output equality, content and
compiler hashes, and clean rejection of unsupported or malformed inputs. Package
size and compiler invocation time are recorded for the synthetic fixture; no
hardware upload measurement is claimed.
