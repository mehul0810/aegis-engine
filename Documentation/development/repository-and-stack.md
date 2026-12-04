# Repository and stack standards

Use `main` as the default branch and `feature/*`, `fix/*`, `perf/*` and `security/*` for development; use `release/*` only when a separate stabilization branch is warranted. Use Conventional Commits and Semantic Versioning. Require automated checks on pull requests under the repository's configured rules. Releases require versioned artifacts, changelog and checksums. This document does not change GitHub rulesets, publish a release or select a license.

Develop with adjacent engine and game checkouts; pin game builds to an exact reviewed engine release or commit. Never release against moving `main`. Use Git LFS or versioned object storage when large assets justify it; keep private game material in the game repository or its authorized storage. An explicit proprietary or approved open-source license remains an owner decision; public visibility does not choose a license.

## Native stack

- **Swift/Foundation/AppKit:** current lifecycle, higher-level APIs, serialization and native windowing. SwiftUI is planned for suitable native tools and editor UI.
- **C++20 / Objective-C++:** candidates for measured hot paths and narrow interoperability. Do not add a bridge or rewrite working Swift before evidence shows it is needed.
- **Metal/MSL:** rendering and GPU compute; Metal-cpp where C++ actually owns a render path. MetalFX spatial or temporal when supported and proven against the target.
- **Accelerate/SIMD/ARM NEON:** measured CPU math and vector processing. Core Audio or AVAudioEngine for audio; Game Controller for input; Core ML only for justified on-device inference.
- **Xcode, Instruments and OSLog/signposts:** development and profiling. Validate API deployment availability separately from device GPU capabilities.

Apple references: [Metal](https://developer.apple.com/metal/), [MetalFX](https://developer.apple.com/documentation/metalfx), [Metal-cpp](https://developer.apple.com/metal/cpp/), [Accelerate](https://developer.apple.com/accelerate/), [Machine learning](https://developer.apple.com/machine-learning/), [Apple games](https://developer.apple.com/games/).

## Candidate components

Jolt Physics is pinned for the experimental bounded worlds and capsule-controller paths in `AegisPhysics`; this does not establish production physics. Recast/Detour remain candidates for a broader navigation system. The current Core tile-local pathfinding reference is internal and is not a public navigation API. Evaluate meshoptimizer (geometry and LOD), cgltf (glTF ingest), MikkTSpace (tangents), Zstandard (compression), Ozz (animation) and Tracy (profiling) when each has a measured need. Use Blender for authoring. Before adding a dependency check its license and redistribution terms, maintenance, security posture, deployment compatibility, test boundaries, version pinning, and measured runtime impact.
