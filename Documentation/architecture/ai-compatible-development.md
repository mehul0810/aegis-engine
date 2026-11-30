# AI-compatible development

## Intent

AEGIS is a repository that AI coding tools can inspect and change directly. The tool opens a local checkout, follows repository instructions, reads the capability registry and uses the same build, test, and review path as a human contributor. AEGIS does not require an MCP gateway, agent server, model-provider account, or AI runtime dependency.

“One request” describes an iterative development objective, not a promise that one generation can create a production game without inspection. The coding tool should plan a bounded increment, edit the actual project, build and test, repair failures, and report what it verified. The shipped game runtime remains deterministic and does not need a language model.

## Repository contract

- [`AGENTS.md`](../../AGENTS.md) is the canonical engineering instruction file. Tool-specific shims should stay small and point to it.
- [`CAPABILITIES.json`](../../CAPABILITIES.json) is the machine-readable inventory of implemented, partial, research-only, missing, and unverified capabilities. Each entry links to repo evidence and names its limits.
- SwiftPM is the build system. Current entry points are `swift test`, `swift build -c release`, `swift run -c release aegis-demo`, and `swift run -c release aegis-benchmark` with the arguments documented in [`README.md`](../../README.md). There is no unified `aegis` CLI, project generator, or general game-scaffolding command.
- Keep consumer game rules and private content in the game repository. Integrate an exact reviewed AEGIS revision rather than tracking a moving branch.

## World scale belongs to the game

An AEGIS game defines its total world extent, coordinate conventions, partitioning, streaming distances, and hardware budgets. The engine must not impose a global map-area or world-coordinate maximum. It must still bound each input file, asset, partition, decompression operation, active entity/work set, resident resource budget, and allocation. Those local bounds protect the runtime without limiting the total world that a game can describe and stream.

The bundled `StreetPack` is a lab-only scene format, currently limited to a 32 KiB input, 64 buildings, 8 interiors, a 256 m footprint, and ±1,024 m coordinates. It encodes the existing street lab assumptions and is not a general world or streaming API. The 0.25 km² first-game slice and 64+ km² long-term charter goals are game milestones, not engine limits.

## Current onboarding sequence

1. Read `CAPABILITIES.json`; open the linked source and tests before relying on a feature.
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

## Not provided yet

The repository does not currently provide a stable external game SDK, game-project template, general engine lifecycle manager, jobs system, ECS, general resource accounting/residency manager, generic scene authoring/streaming API, production asset compiler, skeletal animation runtime, general physics integration, or a tool-agnostic automated agent test suite. These are engineering gates, not capabilities implied by repository instructions. Add each only with a real consumer, documented boundary, security limits, and repeatable acceptance evidence.

The [pinned scene sample](../../Samples/PinnedScene/README.md) demonstrates exact remote SwiftPM resolution, a versioned scene fixture, headless inspection, and the public native host in a separate checkout. The next gate is an independent playable consumer with game-owned updates, automated controls and reproducible packaging.
