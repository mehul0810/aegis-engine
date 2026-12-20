# Capability qualification record v1

The [discovery index](capability-index.json) uses schema version 3. The validator
resolves it into the original schema version 2 in memory. A capability claiming maturity
Level 3 (`production_validated`) must include an additive `qualification` object
validated by `Scripts/validate-capabilities.py`. The validator does not change
the interpretation of Levels 0–2. A record on any of those levels is ignored.
Level 4 (`release_ready`) retains the reviewed runtime or offline record and requires
[additional release evidence](../adr/0217-release-evidence.md).

The record is versioned separately with `schemaVersion: 1`. It binds the
capability ID and supported scope to a 40-character engine commit, an
independent consumer ID and commit, and a workload ID, version, and consumer
commit. The workload commit must equal the consumer commit. This catches records
that mix revisions or describe a workload from another consumer revision.

## Evidence and decision

Every record includes a frozen acceptance budget ID, UTC freeze time, and
SHA-256 digest. The budget contains a bounded list of required gates. Each gate
names its criterion, comparison (`lte` or `gte`), numeric threshold, and unit.
The digest is SHA-256 of canonical JSON (UTF-8, sorted keys, compact separators,
no non-finite numbers) for the budget object with its `sha256` field omitted.
Every claimed tier must report each gate as `passed`, `failed`, or
`not_applicable`. A failed gate rejects the Level 3 claim. A not-applicable gate
needs a rationale and must not include a measurement. A passed gate needs a
measurement with a matching unit that satisfies its threshold. The recorded
measurement and gate decision must agree. Reviewers still judge whether the
workload, thresholds, and results justify the declared scope.

Evidence records bind the engine build, consumer build, and workload to their
declared revisions and IDs. Runtime records add one hardware report and one
physical-run evidence record per claimed tier. The hardware report digest must
match the canonical JSON digest of the embedded version 1 or 2
`NativeHardwareReport` snapshot. A tier result's `runEvidenceSha256` identifies
the underlying capture report or bundle; `resultSha256` hashes that tier
result's canonical JSON with its `resultSha256` field omitted. The matching
`runtime_run` evidence record must repeat the tier, capture time, revisions,
workload, output mode and result digest. Its `sha256` must match
`runEvidenceSha256`, while its `resultSha256` must match the tier result.

Offline-tool records use the same distinction. `offlineRun.runEvidenceSha256`
identifies the actual run log or report. `offlineRun.resultSha256` hashes the
canonical `offlineRun` object with that field omitted. The `offline_run`
evidence record's `sha256` and `resultSha256` must match those two fields,
respectively. This keeps the public-safe summary separate from the underlying
run artifact. Evidence may reference a public repository file, whose bytes and
digest are checked, or carry a public-safe summary and stable digest for
private material. Do not include private game identifiers, authored content,
or private evidence paths in the registry.

The reviewer decision must be `approved`, with reviewer identity and a UTC
timestamp. `failureRecoveryChecks` records failure conditions and observed
recovery. `exclusions` records remaining gaps and may be empty only when no
exclusions remain. The validator checks shape, consistency, and bounds; it does
not authenticate who produced a capture or decide whether evidence is persuasive.

## Runtime and offline requirements

For `workload.kind: "runtime"`, `requiredTiers` declares the supported hardware
tiers and `tierResults` must contain exactly one result for each. Each result
records the tested hardware, output mode, pass/fail result, measurements, and a
version 1 or 2 `NativeHardwareReport`. Its required fields are the schema version,
macOS version, active logical CPU count, physical memory, and thermal state;
the optional GPU and display fields follow the corresponding report schema.
When a version 2 report includes GPU data, preserve its three Metal 4 support
flags in the report and its digest. Do not backfill flags into version 1. The
report snapshot uses fields emitted by `aegis-demo --hardware-report`; its digest
is linked from the corresponding hardware evidence record.
`runtime_run` evidence must also carry `capturedAtUTC`, exact engine and
consumer revisions, workload ID and version, output mode, and the tier result
digest. The runtime tier's `runEvidenceSha256` and that evidence record's
`sha256` identify the physical capture artifact independently of the public
summary. The freeze/capture/review order is enforced:

`acceptanceBudgets.frozenAtUTC <= tierResults[].capturedAtUTC <= review.reviewedAtUTC`

The matching runtime evidence record repeats the tier timestamp and must agree
with the qualification's revisions and workload. The accepted synthetic
runtime record in [Scripts/test-capabilities.py](../../Scripts/test-capabilities.py)
shows the full record shape and computes the canonical digests.

For `workload.kind: "offline_tool"`, `offlineRun` records the physical host
model, macOS version, architecture, active logical CPU count, physical memory,
start and finish times, elapsed seconds, and measured peak memory. If memory
does not apply, the record must say why. It uses the same frozen gates, measured
results, and pass/fail rules as runtime records. Both run timestamps must be at
or after the budget freeze and at or before the reviewer decision. The offline
record's `runEvidenceSha256` identifies the actual tool output, while
`resultSha256` binds its recorded host, timing, gates, and measurements.

## Bounds

The registry remains capped at 256 KiB and JSON nesting depth 64. Qualification
records allow at most 8 runtime tiers, 32 gates, 32 measured values, 16
failure/recovery checks, 16 exclusions, and 24 evidence records each. A public
evidence path must be canonical, repository-relative, stay inside the checkout,
avoid symlinks, and match its SHA-256. Public evidence is limited to 1 MiB per
file, 32 files per registry, and 16 MiB total. The offline duration is capped
at one year. These limits bound path resolution, file reads, hashing, and
validation work.

No capability is promoted by synthetic tests. A real Level 3 claim still needs
its pinned consumer, applicable physical hardware evidence, independent review,
and all required gates to pass.

See the [17 December functional review](functional-qualification-2026-12-17.md)
for the exact new scopes, broader implementation notes and outstanding evidence.
The [inventory command](validation-lab.md#registry-inventory) distinguishes matched
receipts from those measured on other revisions.

### Supporting implementation paths

When a capability's evidence array includes [the evidence index](evidence-index.json),
look up that capability ID for its remaining implementation paths. The validator
reads only this fixed index, with the same 256 KiB, depth and duplicate-key
checks as the registry. It requires matching IDs and checks the combined list
of up to 16 implementation paths per capability for containment and existence.

### Loading the discovery index

For each Level 3 or 4 scope, `qualificationSHA256` is the lowercase SHA-256 of
the complete v1 qualification including its review. Store the exact canonical
UTF-8 JSON bytes in `qualifications/<digest>.json`. Use sorted keys,
no extra whitespace, unescaped Unicode, finite numbers and no trailing newline.
The reader accepts only a regular file under the fixed directory. It checks
the raw digest, canonical digest and capability ID before applying the existing
validation rules. No inline override or legacy fallback is allowed in the index.
The index and evidence map each remain bounded to 256 KiB and depth 64.
Qualification files have a separate 64 KiB limit per record, 2 MiB in aggregate
and at most 128 references. Keep superseded records for historical review.

Run `python3 Scripts/validate-capabilities.py` from the project root. For old
clients, `--export-v2` writes the validated inline document on standard output
if it fits the old bound. Check exit status before publishing that output.
Larger inventories require an index-aware client. The unchanged root
[CAPABILITIES.json](../../CAPABILITIES.json) preserves the v2 snapshot from
`f787357`. It does not follow later changes. Use the [inventory and refresh
commands](validation-lab.md#registry-inventory) for current work.
