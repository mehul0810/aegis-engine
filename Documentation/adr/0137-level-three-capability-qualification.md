# ADR 0137: Require qualification records for Level 3 capability claims

## Status

Accepted for capability-validator v1. No capability promotion is included.

## Context

The capability registry records a maturity level and label, but the validator
previously accepted a Level 3 claim after changing only those two fields. Source
references and limitations did not bind the claim to a pinned engine revision,
independent consumer, versioned workload, frozen budgets, measured results,
hardware, failure recovery, or a review decision.

Issue #92 scopes this check to Level 3 evidence presence and consistency. Human
review remains responsible for deciding whether evidence supports the declared
scope. The registry currently has no Level 3 entries, so this change does not
need to migrate a real claim.

## Decision

Keep the registry at schema version 2 and add an optional per-capability
qualification object, required when maturityLevel is 3. Version that object
separately as schema version 1. Leave the current CAPABILITIES.json unchanged;
synthetic in-memory fixtures exercise the Level 3 path.

Bind a record to its capability ID and supported scope, full engine and
independent-consumer revisions, a versioned workload, frozen acceptance
thresholds, measured gate results, evidence digests, failure/recovery checks,
review decision, and explicit exclusions. Runtime records include the existing
NativeHardwareReport v1 per claimed tier and a matching physical-run evidence
reference. Offline-tool records include the physical host, elapsed time,
measured memory or a reason it does not apply, and a separate digest for the
underlying run artifact.

The validator checks bounded shape, digest consistency, revision and workload
links, declared tier coverage, measured thresholds, and freeze/capture/review
ordering. It does not authenticate evidence producers or decide whether
thresholds and results justify the scope. Public evidence paths are constrained
to regular repository files with matching hashes; private evidence uses only a
public-safe summary and stable digest.

Do not change Levels 0–2 behavior. Level 4 handling is outside this Level 3
policy and remains unchanged. Before the first real Level 3 promotion, verify
the record against its pinned consumer and physical evidence, obtain an
independent review, and check compatibility with registry readers. Any required
breaking registry-format decision needs separate approval.

## Alternatives considered

- Raise the registry schema version and migrate all readers. Rejected because
  the existing Level 0–2 format remains valid and no registry migration is
  needed for this additive, currently unused qualification field.
- Store qualification records in an unlinked sidecar. Rejected because a
  sidecar makes it easier to associate valid evidence with the wrong capability
  or maturity claim.
- Treat a reviewer string or source-path list as sufficient evidence. Rejected
  because those values do not bind revisions, workload, frozen budgets,
  measurements, hardware tiers, or the underlying run artifacts.

## Consequences

The current registry and schema version remain unchanged, and existing
Level 0–2 claims keep their meaning. A future Level 3 entry must include a
versioned qualification record; existing readers that reject unknown
properties must be checked before such an entry is added. Synthetic acceptance
tests prove validator behavior only and do not qualify any engine capability.
Level 4 policy and any real hardware or game-consumer qualification remain
separate work.

## Validation

On the arm64 Mac host running macOS 27.0.1 with Python 3.9.6 and Apple Swift
6.4.0:

- The capability test suite passed with 39 tests; the unchanged registry
  validated with 42 entries.
- A 262,144-byte registry containing one synthetic Level 3 record validated in
  seven runs at a 27.207 ms median (27.042–28.148 ms); process peak RSS was
  28,147,712 bytes.
- swift test passed all 260 tests with no failures.
- swift build -c release passed.

These checks use no real qualification record and do not constitute a
capability promotion or physical hardware qualification.
