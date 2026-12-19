# ADR 0217: Require release evidence in addition to runtime qualification

## Decision

A release claim retains the complete Level 3 record. Previously changing a
level to 4 skipped the Level 3 validator. The initial policy covers runtime
workloads only. Neither a CI result nor a diagnostic preview authorizes release.

`releaseSHA256` identifies a regular JSON file at
`Documentation/development/release-evidence/<digest>.json` under the same
size, depth and parsing limits as the registry. Use canonical JSON SHA-256 as
in the qualification contract. Version 1 carries `schemaVersion`,
`qualificationSHA256` over the full reviewed qualification (including both
pins), `packageSHA256`, `reviewer`, `reviewedAtUTC`, `decision` (approved)
and `tiers` keyed by exactly the required tier IDs.

Each tier binds `hardwareSHA256` to the qualification report and supplies
`controls` keyed by cleanInstall, restartReplay, failureRecovery,
hardwareFallback, visualReview, apiCompatibility and resourceDrain. Each
requires a passed result and sha256 for its supporting evidence. The release
reviewer must independently inspect the actual package on a clean host,
reproduce the route, review captures and verify ownership, compatibility,
fallback, recovery and allocation traces against the claimed scope.

Freeze `limits` before capture with frozenAtUTC, p99FrameMS, peakResidentBytes
and growthBytes. Choose the frame budget for the actual device profile.
Measure growth between equivalent drained checkpoints after warmup, flooring
negative values at zero. Inspect allocation traces for leaks independently.
Record three ordered `sessions` on the same package, two of at least 30 minutes
then one of at least two hours. Include startUTC, endUTC, measured values for
all three limits, passed result and unique captureSHA256 for each session.
Reject interruptions, missing frames and failed controls in review. Retain
failed trials separately. See the synthetic round trip in
[the validator tests](../../Scripts/test-capabilities.py).

## Consequences

The validator checks identity, chronology, bounds and declared results.
It cannot authenticate reviewers, inspect private evidence or establish
continuous playback from timestamps alone. Require independent review of
raw evidence before merging. Inventory exposes the dossier digest and exact
pin match. No automatic promotion, signing, deployment or global hardware claim.

## Reviewing a candidate

Add one `--release-scope ID` per requested capability to
`python3 Scripts/qualification-report.py --inventory --engine SHA --consumer SHA`.
The report retains historical receipts and returns 1 for missing dossiers,
unmatched receipts or direct dependencies below Level 3. It also returns 1
if the requested dossiers identify different packages or lack a single tier
ID and hardware report digest shared across the entire set. Invalid input
returns 2. Exit 0 means only that the inventory checks found no gap.
Reviewers still verify the package bytes, output modes, display configuration
and combined workload on the target device.
