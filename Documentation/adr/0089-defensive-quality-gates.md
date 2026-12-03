# ADR 0089: Enforce defensive input and dependency checks

## Status

Proposed for the issue #8 review. Validation is recorded in the pull request.

## Context

The repository already has deterministic malformed-input and resource-budget tests for its supported asset formats, and SwiftPM pins Jolt Physics by revision. CI did not run the C++ bridge under a sanitizer or enforce that dependency, action, and module-boundary inventories stayed current. Contributors also needed a clear distinction between hosted checks and physical device qualification.

## Decision

Add a deterministic truncation corpus for the bounded StreetPack decoder. Run a required AddressSanitizer job against the Swift test suite on `macos-15`, including the C++ physics bridge. Add a read-only policy check that compares `Package.swift` with `Package.resolved`, requires pinned dependency and action inventory rows, checks read-only workflow permissions and non-persistent checkout credentials, and verifies the existing engine module dependency graph.

Document input limits and fail-closed behavior from the code, plus the current dependency license and the hosted versus hardware checks. The policy checker fails when package or module topology changes without an explicit inventory update.

## Consequences and limits

The sanitizer job adds compile and CI time. AddressSanitizer coverage is limited to code paths executed by the deterministic tests; this does not add fuzzing or prove complete malformed-input coverage. The inventory records license evidence for review but does not automatically decide whether future licenses are acceptable. The module checker intentionally requires edits when product or target boundaries change.

There is no runtime performance cost. No exploit proof of concept, private fixture, or third-party game asset is added. Physical Apple Silicon measurements and interactive rendering remain outside hosted CI evidence.

## Reconsideration

Revisit the sanitizer runner and timeout if the hosted macOS toolchain changes or the required job repeatedly exceeds its time budget. Expand coverage when a bounded fuzzing workflow has a stable, reproducible runner and minimized synthetic regressions can be retained safely.
