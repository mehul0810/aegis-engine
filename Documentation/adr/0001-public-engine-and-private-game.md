# ADR 0001: Separate reusable engine and game repositories

**Status:** Accepted for initial development.

**Problem and alternatives:** The first game must consume AEGIS without exposing private content or requiring a developer-specific checkout. Considered a combined repo, a moving branch dependency, and a private game consuming a pinned engine revision.

**Decision:** Keep AEGIS public and engine-only; keep Monsoon Republic private with an exact SwiftPM revision pin. Preserve existing engine product names. Share the narrow native street host while it has a second consumer; do not treat it as a stable SDK.

**Tradeoffs:** Atomically updating both repositories requires two commits and validation. Independent history protects game materials and permits public engine CI without forcing the private game to run hosted CI. A pinned revision improves reproducibility but must be deliberately upgraded.

**Performance and security:** Sharing the existing AppKit/Metal path avoids duplicate runtime code. Pins do not make code safe; audit updates and keep private asset inputs out of public history.

**Validation and review triggers:** Require a clean remote dependency checkout, a game asset load, deterministic route, and offscreen Metal test. Revisit SDK shape with a real second runtime use case, a renderer API redesign, or a release/versioning policy change.
