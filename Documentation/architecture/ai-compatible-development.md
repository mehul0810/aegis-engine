# AI-compatible development

## Intent

AEGIS is a repository that AI coding tools can inspect and change directly. The tool opens a local checkout, follows repository instructions, reads the capability registry and uses the same build, test, and review path as a human contributor. AEGIS does not require an MCP gateway, agent server, model-provider account, or AI runtime dependency.

“One request” describes an iterative development objective, not a promise that one generation can create a production game without inspection. The coding tool should plan a bounded increment, edit the actual project, build and test, repair failures, and report what it verified. The shipped game runtime remains deterministic and does not need a language model.

## Repository contract

- [`AGENTS.md`](../../AGENTS.md) is the canonical engineering instruction file. Tool-specific shims should stay small and point to it.
- [The capability index](../development/capability-index.json) is the machine-readable inventory of implemented, partial, research-only, missing, and unverified capabilities. Each entry links to repo evidence and names its limits.
- SwiftPM is the build system. Current entry points are `swift test`, `swift build -c release`, `swift run -c release aegis-demo`, and `swift run -c release aegis-benchmark` with the arguments documented in [`README.md`](../../README.md). There is no unified `aegis` CLI or general game-scaffolding command. [`create-clean-room-game.py`](../../Scripts/create-clean-room-game.py) generates two versions of one driving recipe. Both accept the checked-in exact pin or an explicitly supplied full AEGIS commit SHA.
- Keep consumer game rules and private content in the game repository. Integrate an exact reviewed AEGIS revision rather than tracking a moving branch.
- [`Examples/CleanRoomGame`](../../Examples/CleanRoomGame/README.md) is a headless external-package check pinned to one exact AEGIS revision. The Ubuntu job verifies SwiftPM's parsed remote pin. The [local Mac checks](../../TESTING.md#native-checks-on-a-local-mac) run with the lockfile enforced and separately build the route against the candidate commit. The candidate package also compiles a separate [`SceneDocumentConsumer`](../../Examples/SceneDocumentConsumer/scene-v1.json) that loads versioned JSON, resolves game-owned IDs through `AegisAssets`, creates `SceneSnapshotRenderer`, submits the selected view, and checks same-frame pixels when Metal is available. These are experimental contracts, not a stable general game SDK or graphics-quality result.

## World scale belongs to the game

An AEGIS game defines its total world extent, coordinate conventions, partitioning, streaming distances, and hardware budgets. The engine must not impose a global map-area or world-coordinate maximum. It must still bound each input file, asset, partition, decompression operation, active entity/work set, resident resource budget, and allocation. Those local bounds protect the runtime without limiting the total world that a game can describe and stream.

The bundled `StreetPack` is a lab-only scene format, currently limited to a 32 KiB input, 64 buildings, 8 interiors, a 256 m footprint, and ±1,024 m coordinates. It encodes the existing street lab assumptions and is not a general world or streaming API. The 0.25 km² first-game slice and 64+ km² long-term charter goals are game milestones, not engine limits.

The [starter public API inventory](../development/starter-sdk-boundary.md) maps the pinned examples to their engine products, game-owned formats and open SDK contracts.

## Current onboarding sequence

1. Run `python3 Scripts/validate-capabilities.py` and `python3 Scripts/qualification-report.py --roadmap --table`. Read the linked source and tests before relying on a feature. Use `--inventory` for exact scopes and pins.
2. Use the existing SwiftPM products and APIs. If the desired consumer surface does not exist, record the gap and propose a smallest testable engine increment; do not fabricate an API or silently place game rules in engine code.
3. Keep a game checkout separate and pin its engine dependency to an exact reviewed revision.
4. Run the validation commands required by `AGENTS.md`; for renderer changes, include the existing Metal benchmark and visible native sample checks when available.
5. Report the code revision, exact commands, measured outputs, unverified hardware or visuals, and remaining compatibility limits.

## Tool context files

- Codex and other AGENTS.md-compatible agents: [`AGENTS.md`](../../AGENTS.md).
- Gemini CLI: [`GEMINI.md`](../../GEMINI.md), which imports the shared instructions.
- GitHub Copilot: [`.github/copilot-instructions.md`](../../.github/copilot-instructions.md), which points back to the shared instructions and capability registry.
- Claude Code can read repository `AGENTS.md`; see [Claude Code project memory](https://code.claude.com/docs/en/memory).

These files provide context; they do not enforce approvals or make an AI-generated patch correct. Human review, automated checks, explicit consumer validation, and accurate capability reporting remain required.

## Programmatic game development boundaries

The [driving recipe](../development/clean-room-recipe.md) creates a headless
SwiftPM package from one bounded objective. An agent can run the scene CLI,
generate the project, launch the drive and verify a changed destination.
The authoring tool, template, controls and dependencies are trusted inputs.
Version 1 selects a marker position. Version 2 also selects a regional
handoff position and supports inspection, checkpointing, fresh-process
resume and durable completion on the same fixed-input drive. An optional
[vehicle digest](../development/clean-room-recipe.md#replace-the-regional-vehicle)
binds a local cooked mesh without changing the route or checkpoint format.
Neither version accepts source code.
The [local packaging command](../development/clean-room-recipe.md#package-a-generated-game-locally)
verifies a pristine project, rebuilds its trusted inputs, and tests the
relocated executable headlessly after removing the build tree. Version 2
also provides [native keyboard play and offscreen inspection](../development/clean-room-recipe.md#play-and-inspect-the-regional-route)
through public platform and renderer products. The generated game binds
[its own actors](../development/clean-room-recipe.md#supplying-actors-from-a-game),
advances a skinned pedestrian from accepted simulation steps and selects
shadow coverage without changing simulation or engine sources.

The original clean-room fixture exercises an older exact pin. The separate
candidate-checkout smoke loads a static scene and one bundled mesh through a
game-owned lookup, submits a frame using `SceneSnapshotRenderer` and checks
same-frame GPU readback when Metal is available. The
[pinned scene sample](../../Samples/PinnedScene/README.md) exercises remote
SwiftPM resolution, inspection and the public native host.

These are engine-owned examples. General project scaffolding, stable SDK,
independent game iteration and reproducible distribution remain open. The
current generator creates a fixed-route headless example and does not accept
game source code. The next exercise needs game-owned updates, visible
presentation and resize, a material and residency workflow, and an independent
developer or agent working from a clean, reviewed pin. Use the
[capability registry](../development/capability-index.json) to check the
scope of each subsystem.
