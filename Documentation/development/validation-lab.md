# AEGIS Validation Lab v1

Run from the repository root on macOS with the engine toolchain. These
development scripts are outside the SwiftPM game products. Only run a trusted
checkout and trusted local release binaries. Build before recording evidence.

```sh
swift build -c release
python3 Scripts/validation-lab.py list
python3 Scripts/validation-lab.py inspect temporal recovery
python3 Scripts/validation-lab.py run temporal recovery weather > /tmp/aegis-reference.json
python3 Scripts/validation-lab.py compare < /tmp/aegis-reference.json
echo '{"schemaVersion":1,"scenarios":["recovery","rig"]}' | python3 Scripts/validation-lab.py manifest
python3 Scripts/test-validation-lab.py
```

The CLI runs offscreen or headless. For optional foreground inspection run
`swift Scripts/ValidationLab.swift`. Select a row with the arrow keys, then
choose Run selected or Cancel. The selectable output contains the JSON receipt.
`swift Scripts/ValidationLab.swift --self-check` opens the actual launcher and
runs temporal then recovery through its selection and button callbacks.

## Workload and receipt contract

The catalog in [validation-lab.py](../../Scripts/validation-lab.py) is the single
allowlist. A request can select distinct IDs only. It cannot supply arguments,
file paths, environment overrides or commands. Version 1 accepts at most 4,096
request bytes. Blocked and unavailable entries describe missing integration.
A missing product is unavailable and a missing required GPU is unsupported.
These outcomes never count as passes. Diagnostic-only entries can pass their
local checks without qualifying performance.

Each invocation uses a separate direct process with a 30 second deadline and
64 KiB stdout limit. A failed or timed-out child stops that scenario. Other
selected scenarios still run. Interrupt or Cancel stops the active process,
reaps it and cancels the batch. Workloads own their internal resource caps.
Do not register a command that launches descendants or accepts untrusted inputs.
An entry can repeat twice, with one deadline per execution. Results above
8 KiB retain their digest only. Weather uses three temporary 960 × 540 PNGs
with a 4 MiB read cap each. The receipt preserves hashes and the files are
removed at the end of the check.

The envelope includes schema version, synthetic evidence scope, status,
checkout revision, catalog digest, OS, architecture and device information.
Each runnable entry identifies the fixed input, command, workload digest,
executable SHA-256 and elapsed wall time. A null seed means no random input.
The checkout revision does not attest to the binary's source. Rebuild a clean
checkout at each pinned revision and record its separate build provenance.
A GPU family and name do not uniquely identify a physical device.

Temporal checks require exact reset and bypass pixels and positive paired
contributions. Recovery checks route order, completion, bounded residency and
reset. Both rerun in fresh processes and require exact repeated JSON values.
Compare accepts up to 64 KiB of prior successful receipts for these two
workloads and weather, checks device fields and catalog identity and compares
result hashes, excluding timings. It does not compare performance or accept
untrusted evidence for qualification. Exit codes are 0 for success, 1 for
incomplete or different results, 2 for invalid input/environment and 130 for
cancellation. These are synthetic diagnostics, never physical frame ledgers or
Level 3 records. Use the existing physical capture evaluator for qualification.

Weather receipt comparison and matrix reporting also check the 960 × 540
dimensions, all three PNG digest fields and distinct storm and control digests.
This catches inconsistent records without authenticating the underlying images.

To add a scenario, first provide a bounded, fail-closed command in an existing
development executable. Register its fixed flag, availability, capability ID
and owning issue in CATALOG. Add output checks and failure tests, then exercise
the CLI and native launcher. Keep fixtures public-safe and outside game packages.

## Evidence matrix v1

Save the JSON from a lab run, then run both commands in the same checkout.

```sh
python3 Scripts/validation-lab.py run temporal recovery weather > /tmp/aegis-receipt.json
python3 Scripts/validation-lab.py matrix < /tmp/aegis-receipt.json
python3 Scripts/validation-lab.py table < /tmp/aegis-receipt.json
```

The catalog maps each workload to its capability and owning issue. Reports bind
the raw receipt digest, current checkout and catalog. Lab success is diagnostic-only.
Blocked or unavailable work is skipped, absent work is missing, unsupported hardware
is separate, and failed or timed-out work reports fail. Exit zero means the report
was generated. The consumer column covers the capability's separately reviewed scope
and workload only. It requires a validated Level 3 registry record at this revision.
Records for other workload IDs, versions or kinds leave the consumer column
missing and contribute no evidence. A matching workload with a different engine
revision rejects the report. Run python3 Scripts/validate-capabilities.py for
individual registry failures.
No lab receipt authenticates a binary build or substitutes for physical capture,
replay or independent game review.

The v1 mapping requires a reviewed runtime workload named
`aegis.issue-<issue number>.<scenario ID>` at version `1`. The registry validator
checks the workload revision against its consumer pin. Other scopes and offline
tools retain their separate capability evidence and leave this runtime gate missing.

## Functional report bridge v1 (#184)

Read `labResultSHA256` for the checked diagnostic output and
`consumerResultSHA256` for the validated consumer tier result. Either can be
absent. A successful diagnostic cannot replace the consumer digest. For
compatibility, `resultSHA256` still carries the lab digest when available,
otherwise the consumer digest. Use the named fields when comparing results.
A missing product pin leaves the lab unsupported even if consumer evidence
passes.

The lab and report resolve a single commit in the engine root's own
`.git` directory or worktree file. Checkout lookup discards inherited
`GIT_*` variables. On macOS it uses the Command Line Tools Git directly
when the executable and its ancestors are root owned, free of symlinks
and have no group or other write bits. Otherwise it selects `/usr/bin/git`.
A failed command is never retried. Only one complete lowercase SHA-1
line is accepted. A source archive needs a real checkout for this check.

If the report exits 2 with `check=checkout-timeout`, the optional `phase`
shows where the shared five-second revision lookup deadline expired.
`launch` means the budget was exhausted by the time process creation
returned, `output` means the pipe had not reached EOF, and `exit` means
the exit check ran out of time after EOF. These labels do not diagnose
the underlying cause. Discard any partial output and check the runner
and checkout before rerunning. A successful exit and complete output
are both required.

For an output timeout, `childExited` reports whether a nonblocking poll
observed the direct Git process exit before cleanup. `receivedOutput`
indicates whether the reader collected any stdout bytes. These optional
booleans distinguish a still-running process with no observed output from
an exited process whose pipe never reached observed EOF. They cannot
identify an inherited writer or prove that a revision was read. Neither
observation extends the deadline, permits a partial result or exposes the
bytes. A timed-out workload stays a failed row in the JSON
report with `reason=timeout` and the same optional labels in `timeoutPhase`.
Older receipts without a phase still report failure.

Generate a receipt from a clean, pinned release checkout with the catalog command
`python3 Scripts/validation-lab.py run recovery > lab.json`. From a checkout at
the same HEAD, run the following with independently recorded expectations.

    python3 Scripts/qualification-report.py lab.json --binary-sha256 DEMO_SHA256 \
      --candidate STATIC_ENTRY.json --capture PRIVATE_RUN.json \
      --consumer CONSUMER_COMMIT --budget FROZEN_BUDGET_SHA256 \
      --reviewed-sha256 APPROVED_ENTRY_SHA256

Add --table for a readable matrix. Use --benchmark-sha256 for benchmark-backed
scenarios. Missing product pins yield unsupported for those passing rows.
Omit all five consumer arguments for a lab-only report. The CLI accepts one
regular lab file up to 64 KiB and two regular consumer files up to 256 KiB
each. Use private trusted directories. Final symlinks and duplicate JSON
fields are rejected. Capture v1 here means the private functional run already
bound to the single tier's runEvidenceSha256. It must repeat engine, consumer,
scope, hardware, budget and capturedAtUTC. Do not commit private files.

Mapping v1 reads lab workload IDs, capability IDs and issue owners from the
existing catalog and adds the independent static_scene_v5 runtime workload
version 1.0 for static_mesh_and_material_pack under #6. Its gates are the
externally pinned frozen budget and all required measurements, review and
recovery checks. The candidate is evaluated through the existing registry
validator in memory. The lab and consumer can exercise different capabilities.
Neither supplies the other's missing rows. Prior reviewed candidate and binary
hashes are caller trust anchors. The bridge cannot authenticate a reviewer or
establish source provenance from a binary alone. Keep build records separately.


For the other fixed runtime catalog rows, optionally supply one explicitly reviewed,
single-tier functional consumer receipt per scenario:

    python3 Scripts/qualification-report.py lab.json --binary-sha256 DEMO_SHA256 \
      --mapped-consumer recovery ENTRY.json CAPTURE.json CONSUMER_SHA BUDGET_SHA REVIEWED_SHA

The six arguments can be repeated for distinct catalog IDs only. The existing
catalog decides the capability, issue owner, and exact workload ID/version.
The reviewed raw entry hash, consumer pin and frozen budget hash must be supplied
independently. The private capture uses the existing functional fields and
also repeats the exact qualification workload object, tier and output mode.
The authoritative validator verifies the candidate in memory; the capture and
hardware/result hashes, accepted workload and review timestamp are reported.
A mismatched or duplicate mapping rejects the report; it never borrows evidence
from another workload for the same capability. No caller filenames or raw
private content are reported. Lab verdicts and consumer verdicts are independent:
a consumer receipt cannot convert a failed lab check into a pass.
This is still a functional, single-tier bridge, not a substitute for the
three-run physical evaluator or proof of consumer authenticity.

A successful lab check is diagnostic-only. Failed and timed-out scenarios
map to fail, blocked and unavailable to skipped, missing inputs to missing,
and unsupported devices to unsupported. A pass applies only to the reviewed
consumer scope. Exit 0 means a report was generated without a failed lab row,
1 indicates a failed lab row, and 2 rejects invalid input. Consult each row and
its owner link even for exit 0. No issue or registry is updated.

Performance is always unsupported here. Use report-physical-mac-captures.py
and the frame ledger producer for complete independent physical bundles,
including frame identities, visual review, memory, timings and thermal gates.
This bridge cannot qualify 4K, a new hardware tier or an offline workflow.

## Registry inventory

Generate the production roadmap from the validated [discovery index](capability-index.json).

```sh
python3 Scripts/qualification-report.py --roadmap --table
python3 Scripts/qualification-report.py --roadmap --changed Sources/Core/EngineRuntime.swift
python3 Scripts/qualification-report.py --roadmap --changed Shaders/Geometry/Street.metal --table
```

The JSON output includes maturity counts, issue owners, family gaps and implementation
gates. `relatedLevels` describes individual entries. An empty family mapping means
there is no corresponding registered scope. No family inherits approval.
Repeat `--changed` for up to 128 repository-relative paths of at most 256 characters.
The command compares names without opening supplied paths. `refresh.reviewOrder`
includes direct evidence owners and transitive dependants, prerequisites first.
Shared build and shader inputs or any unknown path trigger review of all scopes.
Evidence links cannot enumerate every indirect dependency. Inspect callers, resource
changes and pin pairs even for scopes outside this advisory list. With no paths
the command reports the roadmap without scheduling any refresh.

Run `python3 Scripts/qualification-report.py --inventory` to list all entries
in registry order, count each level and identify direct dependencies below
Level 3. Add `--engine ENGINE_COMMIT --consumer CONSUMER_COMMIT` together to
check a specific pair of full lowercase commit hashes.

Add `--table` after `--inventory` for a readable summary. Rows with different
pins identify which of the engine and consumer revisions differ. The JSON
field `mismatchedPins` appears only on those rows. The table also shows gaps
for each requested `--release-scope`, with all other scopes marked unchecked.
Use JSON for the full revision and evidence digests.

The report validates the registry before emitting any scope. A Level 3 row
shows its precise workload, scope, exclusions, review time, frozen budget
digest and runtime or offline capture digests. Without a requested pair the
status is `recorded`. With both commits supplied it is `match` or
`different-pins`. Level 4 retains the receipt and adds
`dossierVersion`, `releaseSHA256`, `packageSHA256` and either `hardwareByTier` for runtime
or `offlineHostSHA256` for offline tools. Lower levels without
receipts report `absent`. Status 2 signals a rejected request or registry.
Without a release scope, status 0 means the inventory was read successfully.

For a combined candidate, repeat `--release-scope ID` with both pins supplied.
Status 1 identifies gaps in the requested set. The gap
`unbound-runtime-receipts` requires [new runtime evidence](../adr/0266-bound-runtime-evidence.md)
collected against the frozen package and profile. The gap
`missing-offline-release-dossier` requires the [offline contract](../adr/0217-release-evidence.md#offline-tools).
For `mixed-release-workloads`, assess the tool and runtime separately.
For `different-offline-hosts`, collect matching physical host evidence
for all tools in the package. For `different-release-packages`,
compare the package digests and retest on one build. For
`no-common-hardware-report`, find the missing tier and hardware digest
in each row and collect matching evidence. Pairwise overlap is insufficient.
A shared report does not verify output modes or physical presentation.
See [release review requirements](../adr/0217-release-evidence.md).

This inspection cannot authenticate private artifacts, transfer an approval
to another revision, score a dependent system or change maturity. Use the
separate lab and consumer commands above for evidence checks.

## Audio/picture timing diagnostics (#197)

The optional [A/V contact timing evaluator](av-timing.md) accepts a frozen
profile and a bounded numeric event ledger from a separately instrumented
consumer. Keep the result alongside the physical capture and independent
review; it does not replace frame-ledger validation or qualify hardware.

### Diagnostic reports for rejected mapped receipts

By default an invalid mapped consumer input rejects the full report.
When reviewing several independently pinned scenarios, add
`--diagnose-mapped-consumers` to preserve the other valid lab/consumer rows
while showing each rejected mapped receipt as `consumer: rejected`, with
`consumerReason: receipt-unavailable` or `contract-rejected`. Rejected
rows never receive the passed-receipt provenance fields and the command
returns exit code 2 whenever one exists. This is distinct from missing
(unprovided) or measured failure; untrusted evidence must not be scored as
a physical result. Unknown or duplicate scenario IDs and invalid lab
receipts still reject the whole report, and nothing promotes capabilities.
