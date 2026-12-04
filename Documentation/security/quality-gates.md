# Input and CI security inventory

This file records the current bounded data formats and the repository checks that enforce them. Limits are local input and resource budgets; they do not set an engine-wide world-coordinate or map-area maximum. Format behavior is fail-closed: malformed, unsupported, over-budget, or invalid values return typed errors. These checks use deterministic synthetic fixtures and do not reproduce vulnerabilities.

## Input boundaries

| Boundary | Supported limit | Rejection and evidence |
| --- | --- | --- |
| Data-only scene document | 4 MiB encoded JSON; nesting depth 8; 100,000 structural items; 16 views; 4,096 instances; 16 MiB logical payload | Reject malformed JSON, unsupported versions, invalid values, or any exceeded budget. It carries no paths, scripts, or URLs. [SceneDocument.swift](../../Sources/Core/SceneDocument.swift) |
| StreetPack lab fixture | 32 KiB; 64 buildings; 8 interiors; 256 m footprint; coordinates within ±1,024 m | Rejects malformed or invalid geometry. These are lab-format limits, not general world limits. [StreetPack.swift](../../Sources/Assets/StreetPack.swift), [ScenePackTests.swift](../../Tests/Security/ScenePackTests.swift) |
| Static mesh pack | JSON up to 768 KiB; binary up to 16 MiB; at most 4,096 vertices, 12,288 indices, 16 materials, and 64 submeshes; texture dimensions at most 1,024 × 1,024 (legacy JSON textures at most 256 × 256) | Rejects unsupported versions, invalid references, invalid partitions, malformed or over-budget data. [StaticMeshPack.swift](../../Sources/Assets/StaticMeshPack.swift), [StaticMeshBinaryPack.swift](../../Sources/Assets/StaticMeshBinaryPack.swift), [SceneMesh.swift](../../Sources/Core/SceneMesh.swift) |
| Skinned mesh pack | 2 MiB; 256 joints; 4,096 keyframes; 100,000 JSON tokens in the lab preset | Caller-supplied limits are checked when constructed; malformed skeleton, binding, or clip data is rejected. [SkinnedMeshPack.swift](../../Sources/Assets/SkinnedMeshPack.swift) |
| Static glTF/GLB compiler | 24 MiB input; 16 MiB buffer; 4 MiB decoded base-color bytes; 8 MiB decoded material-image bytes | Supports a static, embedded subset and rejects unsupported or invalid input. It does not decompress buffers. [GLTFStaticMeshCompiler.swift](../../Sources/Assets/GLTFStaticMeshCompiler.swift) |
| Scene mesh asset catalog | Default 128 unique meshes, 64 MiB aggregate source bytes, 128 MiB aggregate logical bytes; hard limits 1,024 meshes and 1 GiB for each aggregate budget | Checks source budget before reading the next pack and checks logical bytes before admitting decoded content. Logical bytes do not include allocator overhead or GPU residency. [SceneMeshAssetCatalog.swift](../../Sources/Assets/SceneMeshAssetCatalog.swift) |
| Raw RGBA8 raster | Each dimension is 1–1,024; file size must equal width × height × 4 bytes | Reads a regular file without following a symlink at the final path component and rejects any wrong length. [RawRGBA8Raster.swift](../../Sources/Assets/RawRGBA8Raster.swift), [BoundedAssetFile.swift](../../Sources/Assets/BoundedAssetFile.swift) |
| Radiance RGBE environment | 2 MiB input file | Rejects malformed or unsupported headers, dimensions, scanlines, and over-budget files. [RadianceEnvironmentImage.swift](../../Sources/Assets/RadianceEnvironmentImage.swift) |
| Metal shaders | The compile gate enumerates every checked-in `Shaders/**/*.metal` source and compiles it with the Xcode Metal toolchain | The gate checks engine shader source compilation; it does not accept arbitrary user shader packages. [compile-metal-shaders.py](../../Scripts/compile-metal-shaders.py) |
| Configuration | There is no general user-supplied engine configuration file format in this revision. Public budget/configuration values use validated typed initializers; the scene document above is the supported versioned JSON scene input. | Invalid numeric or count values are rejected by constructors. This is not a blanket bound for game-owned configuration. See tests under [Tests/Security](../../Tests/Security/). |

The parsers and budget constructors are covered by `swift test`. The added prefix corpus checks every proper truncation of a small synthetic StreetPack. Exact memory behavior outside declared budgets is not inferred from logical byte counters.

The bounded parser runner at [run-parser-corpus.py](../../Scripts/run-parser-corpus.py) executes repository-owned synthetic suites for SceneDocument JSON schema v1, lab-only StreetPack JSON v1-v2, StaticMeshPack JSON v1-v5, StaticMeshBinaryPack v1-v2, and SkinnedMeshPack JSON v1. It applies one 300-second wall-clock budget and reports the selected parser editions, format and test pass/fail totals, and explicit skipped entries. It uses the existing defensive fixtures; caller-facing prefix regressions reject every proper truncation of a valid SceneDocument and static-mesh JSON sample. No external corpus or target is needed.

The glTF/GLB 2.0 static importer remains covered by the full Swift and asset-compiler checks; its rendering-linked suite is listed as skipped by this parser-only report. Unversioned Radiance RGBE and raw RGBA8 inputs also retain their focused tests in swift test and are listed as out of scope for this versioned-pack corpus. Exact memory behavior outside declared budgets is not inferred from logical byte counters.

## Contributor security policy

Use public-safe synthetic fixtures or original content in security regressions. Do not commit credentials, private game content, or third-party assets without verified rights. Pin SwiftPM dependencies to reviewed exact revisions and record license evidence for each lockfile entry. Pin GitHub Actions by full commit SHA, keep workflow permissions read-only, and disable persisted checkout credentials. Report suspected vulnerabilities through the private route in [SECURITY.md](../../SECURITY.md); do not publish exploit details or test systems without authorization.

## Dependencies, licenses, and actions

SwiftPM dependencies are pinned in `Package.resolved`. Verify the source and license for each exact pin when changing this inventory. The current dependency's upstream `Package.swift` builds its Jolt source as a C++17 target; the pinned upstream license is MIT.

| SwiftPM identity | Location | Revision | License | License evidence |
| --- | --- | --- | --- | --- |
| `joltphysics` | `https://github.com/untoldengine/JoltPhysics.git` | `31563d34c249147beadee0eb61994dc3b65b57bf` | MIT | [LICENSE at pinned revision](https://github.com/untoldengine/JoltPhysics/blob/31563d34c249147beadee0eb61994dc3b65b57bf/LICENSE) |

The current workflow uses only `actions/checkout` at `11d5960a326750d5838078e36cf38b85af677262` (v4), disables persisted checkout credentials, and grants only `contents: read`. The standard-library checker recognizes only the repository's canonical workflow subset. It rejects lines or structures outside that subset rather than interpreting general YAML:

- Two-space block mappings and step sequences with unquoted keys, no duplicate keys, and LF line endings. Whole-line comments are supported; the checkout pin may carry an inline version comment.
- Top-level `name`, `on`, `permissions`, and `jobs`. Only bare `push` and `pull_request` events are supported. Permissions must explicitly declare read/none scopes, with top-level `contents: read`; an optional read-only job mapping is supported.
- Each job supports `name`, `runs-on` (versioned hosted macOS), `timeout-minutes`, `permissions`, and `steps`. Steps may contain a name and either a shell command or the inventoried, SHA-pinned checkout with exactly `with.persist-credentials: false`. Shell commands are opaque simple scalars or indented literal/folded blocks.
- Flow collections, YAML tags, aliases and anchors, other actions and reusable workflows, and fields outside the recognized schema require a deliberate policy change. This check does not review shell behavior, validate general GitHub syntax, enforce branch protection, or guard against a PR changing the checker itself; changes to the checker and workflow still require review.

`Scripts/test-security-policy.py` verifies the checked-in workflow and deterministic format and policy fixtures. Module boundaries and inventory pins are checked separately by `Scripts/check-security-policy.py`.

| Action | Pinned revision | Privilege and credential policy |
| --- | --- | --- |
| `actions/checkout` | `11d5960a326750d5838078e36cf38b85af677262` | Workflow `contents: read`; `persist-credentials: false` |

## Required and hardware qualification checks

| Gate | Status | Evidence |
| --- | --- | --- |
| Bounded versioned parser corpus | Required in CI | Scripts/run-parser-corpus.py; reports the versioned scene and asset suites, aggregate pass/fail totals, and skipped formats within a fixed 300-second budget. |
| Swift tests, malformed-input and budget regressions | Required in CI | `swift test`; includes bounded JSON/binary fixtures and physics input checks. |
| AddressSanitizer for Core, asset, and physics test targets | Required in CI on `macos-15` | Separate `swift test --sanitize=address --jobs 2 --filter 'AegisCoreTests|AegisPhysicsTests'` job; this covers `Tests/Security` and the C++ physics bridge. The hosted paravirtual Metal renderer tests stay in normal CI and are not counted as sanitizer coverage. If the runner/toolchain cannot provide AddressSanitizer, the selected sanitizer job fails with the toolchain diagnostic; it is not skipped. |
| Release build, Metal source compilation, offscreen reference checks, and clean-room consumer | Required in CI | Listed in `.github/workflows/verify.yml`. Offscreen results are not physical-device or interactive-window proof. |
| Native interactive sample and physical Apple Silicon performance qualification | Hardware/manual qualification | Needed for visible behavior and hardware performance claims; hosted CI success alone does not satisfy it. |

AddressSanitizer adds CI time and is intended to catch memory errors exercised by the deterministic test suite. A full-suite sanitizer attempt on the hosted paravirtual Metal runner reported during an existing renderer test, so the issue #8 sanitizer gate is limited to the parser/security and physics targets. Renderer tests still run in the normal CI job; this does not establish renderer sanitizer coverage or classify that hosted report. This change does not add a fuzzer or claim exhaustive input coverage.
