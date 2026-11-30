# ADR 0024: Repository-first AI coding tools

**Status:** Accepted

## Context

The goal is to let AI coding tools help build games on top of AEGIS while keeping the engine modular and the consumer game's rules and content separate. A gateway or required model service would add another runtime/deployment dependency and would not itself provide stable engine APIs or prove that an agent can use them.

The repository already uses SwiftPM and contains root `AGENTS.md` guidance, provisional products, and a lab whose capabilities range from implemented-limited to research-only. Agents need one reliable place to discover those boundaries before generating code.

## Decision

Use a repository-first workflow: maintain `AGENTS.md` as the canonical coding-agent instructions, add concise native context files that reference it, and maintain a validated `CAPABILITIES.json` with evidence paths and explicit limitations. Agents work directly in a checkout with existing SwiftPM commands and normal code review. No MCP gateway, model-provider API, AI service, or runtime AI dependency is required.

The game project remains separate and pins an exact reviewed engine revision. AI generation is an authoring-time workflow; the shipped game runtime does not depend on an LLM. Do not add a unified CLI, project generator, plugin system, or stable SDK surface until a concrete consumer can exercise and test it.

World extent is defined by each game. AEGIS must not introduce a global map-area or world-coordinate maximum. It must continue to bound individual files, assets, partitions, decompression, active work, resident resources, and allocations. Existing lab format limits are not global world limits.

## Consequences

This makes the current repository more legible to several coding tools without a service dependency. It does not prove broad cross-tool behavior or one-shot game generation. A clean external game-consumer project, stable scene/world APIs, production asset and runtime paths, and repeatable visual and performance acceptance remain future gates. The capability registry validator runs in existing public CI and rejects stale lab/world-bound declarations, invalid maturity status, duplicate IDs, and unsafe or missing evidence paths.

## Reconsider when

An external consumer demonstrates repeated friction that cannot be solved with repository instructions, capability metadata, documented APIs, and ordinary CLI workflows. Any added integration must remain optional, provider-neutral, and justified by a concrete consumer and test.
