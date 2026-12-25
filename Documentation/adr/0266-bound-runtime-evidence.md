# ADR 0266: Bind runtime release evidence to a frozen candidate

## Context

The [v1 dossier](0217-release-evidence.md#runtime-workloads) identifies a
package, but changing that package or the limit freeze time and recomputing
the dossier digest can leave every supporting receipt intact. The trace
format carries no identity. Its evaluation profile also controls minimum
FPS and lap size, which the dossier limits alone do not capture.

## Decision

Use runtime dossier version 3 for new reviews. Preserve v1 for historical
inspection and version 2 for offline tools. Keep the reviewed Level 3
qualification, required tiers, ordered durations, measurements, UTC ordering,
file limits and controls in [ADR 0217](0217-release-evidence.md). Build on
the existing validator and trace evaluator so both check the same thresholds.

### Before collection

Use the exact registry pins, independently recorded package SHA-256 and
[session profile](../development/presented-session.md). For `--hardware-sha256`
use the selected tier's `qualification.tierResults[].hardwareReport.sha256`.
It hashes the canonical `report` object inside `hardwareReport`.
Use a UTC freeze time such as `2026-12-24T00:00:00Z`. Keep the profile and
the output of this command with the private evidence.

```sh
python3 Scripts/qualification-report.py --runtime-candidate CAPABILITY --tier TIER \
  --engine ENGINE_SHA --consumer CONSUMER_SHA --package-sha256 PACKAGE_SHA256 \
  --hardware-sha256 HARDWARE_SHA256 --profile PROFILE --frozen-at FREEZE_UTC
```

The command returns `candidate` and its canonical `candidateSHA256`. The
candidate contains exactly `schemaVersion` (3), `qualificationSHA256`,
`packageSHA256`, `tier`, `hardwareSHA256`, `profileSHA256` over the raw
profile bytes and `limits`. Limits contain `frozenAtUTC`, `p99FrameMS`,
`peakResidentBytes` and `growthBytes`. Byte values are integers. Changing
the package, profile, limits, tier or qualification needs a new collection.
Keep the same candidate for all three sessions in a tier.

### During collection

Have the capturing process write one JSON line before the first lap. Use
the derived digest and the one-based session number (1, 2 or 3).

```json
{"schemaVersion":1,"candidateSHA256":"CANDIDATE_SHA256","session":1}
```

Follow this header with the original drained lap rows. Never add headers
to old traces. After collecting a session use its actual peak RSS and
the matching duration of 1800, 1800 or 7200 seconds.

```sh
python3 Scripts/evaluate-presented-session.py PROFILE TRACE --seconds 1800 \
  --maximum-rss MAX_RSS --candidate-sha256 CANDIDATE_SHA256 --session 1
```

The evaluator checks the header and scores the lap rows. It hashes the
whole file including newlines as `captureSHA256`. In the same bounded pass
it hashes the sequence of presented timestamps as `frameTimesSHA256`,
using one big-endian IEEE 754 binary64 value per timestamp in presentation
order with no separators. Both digests must be distinct across all
sessions and tiers and separate from the other retained evidence.
This detects the same timestamp sequence even if the header, memory
samples or JSON formatting change. Independently inspect raw records
for missing or repeated submissions.

### Review and audit

Use the runtime v1 top-level fields with `schemaVersion` 3. Each tier
contains `hardwareSHA256`, `profileSHA256`, `limits`, `controls` and
`sessions`. Start after qualification review and the freeze.

- Each of the seven controls contains `result` (passed), `sha256` for its
  own evidence artifact and `candidateSHA256`. Keep control artifacts
  distinct across checks and tiers and separate from the profile, package
  and qualification evidence.
- Each session contains `startUTC`, `endUTC`, `result` (passed),
  `p99FrameMS`, `peakResidentBytes`, `growthBytes`, `captureSHA256`,
  `frameTimesSHA256` and `candidateSHA256`.
- Add top-level `reviewSHA256` for a separate independent review artifact.
  Add `approvalSHA256` over the canonical dossier excluding only
  `approvalSHA256`. The complete canonical dossier including approval
  gives the separately retained `--reviewed-sha256`. All canonical hashes
  use the [qualification convention](../development/capability-qualification-v1.md#evidence-and-decision).

Run the [runtime audit](0217-release-evidence.md#consequences) with
`--require-bound` for each tier. The audit verifies the selected profile,
trace headers, both trace digests and measured gates. It reports only
consistency. A legacy audit without the flag labels v1 receipts unbound.
Release preflight reports `unbound-runtime-receipts` for v1.

## Consequences

Header fields are declarations. A digest cannot authenticate a capture,
device, clock, package, reviewer or control artifact. Check the retained
originals, signed application and display evidence independently. Synthetic
checks exercise the format and failure paths only. No registry change,
release or promotion follows from these commands. Revisit the binding if a
trusted capture source can attest to these identities.
