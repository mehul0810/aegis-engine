# Engine and sample package inputs

At engine revision `2cdcd8c67bb85409ca438e5fcab95becafdf4c3c`, the root Swift package and the PinnedScene app use different dependency revisions. Use the manifest and lockfile for the artifact under review. The engine license remains unresolved. This inventory adopts no terms, grants no clearance and changes no distribution status. [Repository standard](repository-and-stack.md) · [Contribution policy](../../CONTRIBUTING.md)

| Source or consumer | Inputs declared at the reviewed revision |
| --- | --- |
| Engine libraries | Core, Assets, Metal and Platform contain Swift source. Physics uses Swift and a C interface to a C++ bridge backed by Jolt. The root package also declares the native demo and GPU benchmark executables. [Package manifest](../../Package.swift) |
| Engine resource bundles | Assets copies `street-v1.json` and `rig-lab-v1.json`. Metal copies five shader sources from the Geometry and PostProcessing directories. [Scenes](../../Sources/Assets/Scenes) · [Geometry](../../Shaders/Geometry) · [PostProcessing](../../Shaders/PostProcessing) |
| Demo and example fixtures | NativeWindow bundles three synthetic sector meshes. SceneDocumentConsumer supplies a scene and triangle mesh. CleanRoomGame uses a separate exact engine pin and depends on Core. The test-only street-corner glTF has its own provenance record and source hash. [Sector mesh ADR](../adr/0055-native-streamed-sector-meshes.md) · [SceneDocumentConsumer](../../Examples/SceneDocumentConsumer/README.md) · [CleanRoomGame manifest](../../Examples/CleanRoomGame/Package.swift) · [Test fixture manifest](../../Tests/Fixtures/AssetManifestV1/manifest.v1.json) |

## When the artifact includes Jolt

The root lockfile pins the JoltPhysics fork at `31563d34c249147beadee0eb61994dc3b65b57bf`. The dependency inventory identifies its license as MIT. At that revision the SHA-256 of the root LICENSE is `800abe35d64ad9defd636ff1ee8c961e06f0ebca3ef8d10083e8aa0e8ef86ac3`. The checkout contains the file, but the fork's SwiftPM target excludes it. Review the staged notice bytes separately when an artifact includes Jolt code. [Engine lockfile](../../Package.resolved) · [Dependency inventory](../security/quality-gates.md) · [Pinned LICENSE](https://github.com/untoldengine/JoltPhysics/blob/31563d34c249147beadee0eb61994dc3b65b57bf/LICENSE)

The fork's manifest also excludes its Assets directory. A full fork archive would include separate asset credits and racetrack license text outside that SwiftPM target. [Pinned manifest](https://github.com/untoldengine/JoltPhysics/blob/31563d34c249147beadee0eb61994dc3b65b57bf/Package.swift) · [Asset credits](https://github.com/untoldengine/JoltPhysics/blob/31563d34c249147beadee0eb61994dc3b65b57bf/Assets/LICENSE) · [Racetrack license](https://github.com/untoldengine/JoltPhysics/blob/31563d34c249147beadee0eb61994dc3b65b57bf/Assets/Racetracks/LICENSE.txt)

## What PinnedScene expects to copy

PinnedScene's sole lockfile entry is AEGIS `20936ba96da5ccc5ba1ea88fd12b5bd8b42d1194`. That engine manifest declares no external package dependencies. The app packager builds with forced resolution, copies the executable and three bundles, writes Info.plist, and applies and verifies an ad hoc signature. Its copy steps do not stage a notice file separately. [Sample lockfile](../../Samples/PinnedScene/Package.resolved) · [Pinned engine manifest](https://github.com/mehul0810/aegis-engine/blob/20936ba96da5ccc5ba1ea88fd12b5bd8b42d1194/Package.swift) · [Packaging script](../../Samples/PinnedScene/Scripts/package-app.py)

| Bundle | Source inputs |
| --- | --- |
| `PinnedScene_PinnedScene.bundle` | The sample checkout supplies `scene.json`, `left.mesh.json` and `right.mesh.json`. |
| `AegisEngine_AegisAssets.bundle` | The pinned engine supplies `street-v1.json`. |
| `AegisEngine_AegisMetal.bundle` | The pinned engine supplies `Street.metal`, `StreetMotion.metal` and `ToneMap.metal`. |

These are declared inputs. The owner's decision on terms and covered artifacts, inspection of a staged app, and comparison of any applicable notice files with their exact pins remain open.
