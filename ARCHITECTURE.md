# Architecture

[`Package.swift`](Package.swift) is the source of truth for the engine's SwiftPM products, targets, source roots, resources, and dependencies. [`CMakeLists.txt`](CMakeLists.txt) is a thin wrapper around `swift build -c release` and `swift test`; it does not declare a second module or resource graph.

Use the generated [repository ownership map](Documentation/development/repository-ownership.md) to find current target ownership, consumer entry points, supported local cooking and shader checks, and empty placeholder directories. It is generated from SwiftPM and checked in CI. Update `Documentation/development/repository-map.json` when ownership or a workflow changes, then run `python3 Scripts/test-repository-ownership.py --write` and `python3 Scripts/test-repository-ownership.py`.

The [capability registry](CAPABILITIES.json) describes current maturity and limitations. A named directory or roadmap goal does not imply an implemented subsystem. In particular, the current walkability tile is not a general navigation system; experimental physics, asset, rendering, and streaming paths are not a stable production SDK. See the [project charter](Documentation/architecture/charter.md), [roadmap](ROADMAP.md), and [first-game integration gate](Documentation/development/first-game-gate.md) for intended direction and remaining acceptance evidence.
