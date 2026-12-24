# ADR 0217: Require release evidence in addition to functional qualification

## Decision

A release claim retains the complete Level 3 record. Previously changing a
level to 4 skipped the Level 3 validator. The reviewed workload selects the
contract. Neither a CI result nor a diagnostic preview authorizes release.

## Runtime workloads

For new runtime reviews use [ADR 0266](0266-bound-runtime-evidence.md).
It extends the following v1 fields and ties the receipts and raw traces
to one frozen candidate per tier.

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
Each capture must also be distinct from the package, qualification evidence,
and all release controls across the dossier's tiers.
Reject interruptions, missing frames and failed controls in review. Retain
failed trials separately. See the synthetic round trip in
[the validator tests](../../Scripts/test-capabilities.py).

## Offline tools

Version 2 is exclusive to a reviewed `offline_tool` workload. Retain the
same digest convention, qualification, package and approval fields as v1.
Require `reviewSHA256` for the independent release review and replace
`tiers` with one `offline` object. The review must cover the exact signed
package, reproducible build, tool version, host and original input and output
manifests. Inspect licensing for the tool, dependencies and distributed content.
Keep restricted material outside the registry.

Before testing, freeze the following fields in `offline`.

- `hostSHA256` hashes the canonical Level 3 `offlineRun.physicalHost`.
  Inspect raw run records to confirm the same physical host. Two machines
  can share a public configuration digest.
- `toolVersion` identifies the executable. `inputSHA256` and `outputSHA256`
  identify the exact input and expected output manifests, including format,
  options and file hashes. Verify these against the reviewed workload.
- `presentationInapplicableReason` explains why the tool has no interactive
  drawable, frame pacing or display target. Inspect generated content in the
  consuming application for `visualReview`.
- `limits` contains `frozenAtUTC`, positive `minCooksPerHour` and
  `p99CookMS`, positive integer `peakResidentBytes` and nonnegative integer
  `growthBytes`. Use the same drained checkpoints as the runtime protocol.

Compute `candidateSHA256` over the canonical JSON object containing just
`qualificationSHA256`, `packageSHA256` and this frozen `offline` object.
Then add `controls` and `sessions` to `offline`. Each individual control
and session must include that candidate digest in its receipt.

Require all v1 controls plus `distributionRights`, `signing`, `notarization`,
`cleanRepeat`, `malformedInput`, `interruptedOutput`, `upgrade` and
`rollback`. Check byte-identical fresh cooks and restart, refusal without
partial publication, preservation of last-good data and subsequent valid
recovery. Verify tool and output compatibility on the supported host.

Keep the same ordered 30, 30 and 120 minute minima. Record `completedCooks`
for the entire session, `p99CookMS` in place of frame time and both byte
measurements. Count only complete matching outputs. Divide count by elapsed
wall hours including stalls. Any incorrect output fails the run. Verify
continuous activity and capture identities independently. The Level 3 run
cannot serve as a release session.

Start sessions only after the Level 3 review and the limit freeze. Use
distinct artifacts for captures and the independent release review. Record
`approvalSHA256` over the canonical object with `candidateSHA256`, completed
`controls`, ordered `sessions`, `reviewSHA256`, `reviewer`, `reviewedAtUTC`
and `decision`. Check this against the reviewer's retained decision. A
digest detects mismatches and cannot authenticate an approver.

## Consequences

The validator checks identity, chronology, bounds and declared results.
It cannot authenticate reviewers, inspect private evidence or establish
continuous playback from timestamps alone. Require independent review of
raw evidence before merging. Inventory exposes the dossier digest and exact
pin match. No automatic promotion, signing, deployment or global hardware claim.

Runtime v1 does not bind its individual control and session receipts to a
candidate digest. Rehashing a dossier after changing its package or limits can
therefore retain stale receipts. Independently verify their package, pins,
hardware, frozen limits and raw captures against the reviewed candidate; a
valid dossier digest alone does not establish this binding. The presented
trace evaluator does not itself record package or hardware identity.

For a private draft against an existing qualified runtime capability, the
optional trace consistency check reuses the release validator and presented
session evaluator:

```sh
python3 Scripts/qualification-report.py --audit-runtime CAPABILITY --require-bound --tier TIER \
  --engine ENGINE_SHA --consumer CONSUMER_SHA --package-sha256 PACKAGE_SHA256 \
  --hardware-sha256 HARDWARE_SHA256 --reviewed-sha256 DOSSIER_SHA256 \
  --profile-sha256 PROFILE_SHA256 --dossier DOSSIER --profile PROFILE \
  --session TRACE_1 MAX_RSS_1 --session TRACE_2 MAX_RSS_2 --session TRACE_3 MAX_RSS_3
```

Omit `--require-bound` only for legacy v1 inspection.
Supply the canonical dossier digest and the raw profile digest separately from
the candidate files. The check compares the exact qualification pins, tier,
package, profile limits, trace digests and reported measurements. It evaluates
two 1,800-second traces and one 7,200-second trace, each allowing at most 20
seconds beyond that duration, against the same profile. A different valid
session duration needs separate review. Exit 0 means these comparisons are
consistent, 1 means a mismatch, and 2 means invalid input. The result never
promotes a capability. Trace timestamps cannot prove that frames were actually
presented or that the whole session was captured. Package, workload and
hardware identity, UTC times, profile freeze, process completion, RSS source
and independent review still require separately retained evidence.

## Reviewing a candidate

Add one `--release-scope ID` per requested capability to
`python3 Scripts/qualification-report.py --inventory --engine SHA --consumer SHA`.
The report retains historical receipts and returns 1 for missing dossiers,
unmatched receipts or direct dependencies below Level 3. It also returns 1
if the requested dossiers identify different packages or mix tool and runtime
workloads. Runtime dossiers must share a tier ID and hardware report digest
across the entire set. Tool dossiers must share a qualified host digest. Invalid input
returns 2. Exit 0 means only that the inventory checks found no gap.
Reviewers still verify the package bytes, output modes, display configuration
and combined workload on the target device.
