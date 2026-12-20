# AEGIS Engine repository guidance

Keep modularity, performance, security, scalability, maintainability, and accessibility in scope from the first change. Preserve public-safe boundaries: no credentials, private game content, or third-party assets without verified rights.

- Use the existing SwiftPM products and keep dependencies one way. Add a target only when a subsystem has a concrete consumer and a testable boundary. Reserved directories are not implemented modules.
- Keep platform and rendering APIs out of engine core. Keep sample content and game rules out of engine interfaces; do not add dependencies merely to populate the directory tree.
- Bound data ingestion and per-frame work before allocating. Add regressions for malformed input or failed preconditions; benchmark performance changes against the same workload.
- Run `swift test` and `swift build -c release`. For shader changes, run `python3 Scripts/compile-metal-shaders.py`; for rendering changes, also run the Metal benchmark and verify visible behavior in the native sample where possible.
- Report measured results and untested claims separately. Do not describe the lab as production game art, a stable SDK, or proof of 4K/30 on a base M1.

Use Conventional Commits and record significant decisions as ADRs under `Documentation/adr`. Review the [charter](Documentation/architecture/charter.md) and [roadmap](ROADMAP.md) before expanding scope. Keep planned gates distinct from demonstrated results.

## Work and qualification gates

- Before editing, check current main, the owning issue, active branches and PRs, and the relevant capability evidence. Reuse existing work. Keep each independently reviewable change isolated and scoped to its issue. Preserve exact consumer pins and verify the combined revision with relevant focused and hosted checks before merging. Close fully completed implementation issues; leave unresolved acceptance and qualification gates visible.
- Keep the macOS 14 deployment floor and default renderer until the separate [macOS 26 and Metal 4 rollout](https://github.com/mehul0810/aegis-engine/issues/123) clears its release-app, fallback, correctness, and hardware gates. Start new techniques as opt-in; select qualified paths from actual API and device capabilities, never from chip names alone.
- Follow the [performance targets](PERFORMANCE.md) and [physical capture contract](Documentation/development/physical-mac-performance-capture.md). Build, CI, synthetic fixtures, and merges are implementation evidence, not Level 3. Promote only the evidenced scope with reproducible results from an independently pinned consumer and physical hardware where required. Keep failed and unverified results distinct.

## AI coding tools

`AGENTS.md` is the repository's canonical coding-agent instruction file. Tool-specific instruction files should point here and stay short; do not maintain conflicting copies. AI tools work directly in a checkout using the repository, shell, SwiftPM, and GitHub workflows. Do not add a required MCP gateway, model service, API key, or AI runtime dependency.

Before using an API or claiming support, read the [current capability index](Documentation/development/capability-index.json) and follow its [qualification records](Documentation/development/capability-qualification-v1.md) and evidence links. [CAPABILITIES.json](CAPABILITIES.json) is the historical v2 snapshot. The current index describes limits. Check API stability separately for each path. Unknown or missing capabilities must be reported as such; do not invent commands or APIs. Use one user request as an iterative development objective: inspect, implement a bounded slice, run the relevant checks, repair failures, and report measured evidence and gaps.

Keep a consuming game's rules, authored assets, credentials, and private fixtures in its own repository. Pin consumers to an exact reviewed AEGIS revision. A game chooses its world extent and loading model: AEGIS must not impose an engine-wide map-area or world-coordinate maximum. Individual files, assets, sectors, active work, resident resources, and allocations still need explicit safety budgets. The bundled `StreetPack` is a small lab fixture format, not a general world API.
