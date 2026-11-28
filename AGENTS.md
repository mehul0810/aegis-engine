# AEGIS Engine repository guidance

Keep modularity, performance, security, scalability, maintainability, and accessibility in scope from the first change. Preserve public-safe boundaries: no credentials, private game content, or third-party assets without verified rights.

- Use the existing SwiftPM products and keep dependencies one way. Add a target only when a subsystem has a concrete consumer and a testable boundary. Reserved directories are not implemented modules.
- Keep platform and rendering APIs out of engine core. Keep sample content and game rules out of engine interfaces; do not add dependencies merely to populate the directory tree.
- Bound data ingestion and per-frame work before allocating. Add regressions for malformed input or failed preconditions; benchmark performance changes against the same workload.
- Run `swift test` and `swift build -c release`. For changes affecting rendering, run the Metal benchmark and verify visible behavior in the native sample where possible.
- Report measured results and untested claims separately. Do not describe the lab as production game art, a stable SDK, or proof of 4K/30 on a base M1.

Use Conventional Commits and record significant decisions as ADRs under `Documentation/adr`. Review the [charter](Documentation/architecture/charter.md) and [roadmap](ROADMAP.md) before expanding scope. Keep planned gates distinct from demonstrated results.
