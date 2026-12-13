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
Run python3 Scripts/validate-capabilities.py for individual registry failures.
No lab receipt authenticates a binary build or substitutes for physical capture,
replay or independent game review.

The v1 mapping requires a reviewed runtime workload named
`aegis.issue-<issue number>.<scenario ID>` at version `1`. The registry validator
checks the workload revision against its consumer pin. Other scopes and offline
tools retain their separate capability evidence and leave this runtime gate missing.
