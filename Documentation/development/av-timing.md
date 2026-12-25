# Audio and picture timing evidence (issue #197)

[Issue #197](https://github.com/mehul0810/aegis-engine/issues/197) owns timing
measurement, not playback compensation. A correctly ordered simulation event
can still appear or sound late. The offline `evaluate-av-timing.py` evaluates
one bounded, independently supplied event ledger, without loading the engine,
playing audio or recording a private stream. It is a diagnostic bridge into
the [physical capture workflow](physical-mac-performance-capture.md) and
[validation-lab reporting](validation-lab.md); it cannot promote a capability.

## Producer contract

Use the same stable event ID at the accepted simulation contact, the first
actually displayed frame containing that contact, and the first output sample
of its corresponding cue. Do not substitute command-buffer submission for
presentation or the mix admission callback for audible output. Collect only
numeric identifiers, sample positions and timestamps; do not retain raw
microphone, screen or dialogue content. For a controlled software estimate,
label the source explicitly. Physical captures require an independently
reviewed calibration (e.g. a synthetic contact and reference pulse measured
by a synchronized instrument); recording or playing the pulse is outside
this tool. Set the shared host monotonic nanosecond epoch, sample position
anchors, and conservative combined audio/video/clock uncertainty; state the
measurement procedure and uncertainty in the private capture evidence. Start
a fresh epoch after a hitch, pause, device reconnect, or scene restart; do
not extrapolate a calibration across a discontinuity. Event IDs may restart
only in a new epoch.

## Frozen profile and trace

Freeze the profile before capture, including exact 40-character lowercase
engine and independent consumer commit IDs, workload SHA-256, a public-safe
hardware-report digest and pseudonymous device labels. Freeze tolerances in
integer nanoseconds and identify events and scenarios expected in each epoch.
A profile requires all six named scenarios (`calibration`, `animated-contact`,
`hitch`, `pause`, `reconnect`, `restart`); repeat them with separate epoch IDs
for each claimed frame-rate/sample-rate/buffer-size combination. A pass applies
only to the explicit profile, not all hardware configurations.

Profile fields (schemaVersion 1):

| Field | Meaning |
| --- | --- |
| `engineRevision`, `consumerRevision`, `workloadSHA256` | Exact pins and workload digest. |
| `device` | `hostProfile`, `audioDevice`, `display` (public-safe IDs), `hardwareSHA256`. |
| `limits` | `maxAbsOffsetNS`, `p95AbsOffsetNS`, `maxDriftNS`, `maxUncertaintyNS`, all nonnegative integer nanoseconds. |
| `epochs` | Ordered list of `id`, `scenario`, `frameRate`, `bufferFrames`, `sampleRate`, `eventIDs` in expected contact order. |

Trace fields (schemaVersion 1): same three pins and identical `device`,
`profileSHA256` (hash of the exact profile bytes), `evidenceScope` (`synthetic`,
`software-estimate`, or `calibrated-physical`), and ordered or unordered `epochs`
matched by ID. Each trace epoch supplies `id`, `scenario`, `frameRate`,
`bufferFrames`, and these separate lanes:

- `clock`: `sampleRate`, `startSample`, `startHostNS`, `endSample`, `endHostNS`,
  `uncertaintyNS`, `calibrationSHA256` (digest of the retained calibration record).
- `simulation`: objects with `eventID`, `hostNS`.
- `video`: objects with `eventID`, `frameID`, `hostNS`.
- `audio`: objects with `eventID`, `samplePosition`.

The two clock anchors must bracket every observation in the epoch. Convert
sample positions by exact rational interpolation between those anchors;
reject implausible rates and inconsistent repeated frame identities. Multiple
contacts can first appear in the same displayed frame. Report missing or duplicate
observations per lane and event ID, including contacts absent from *both* outputs.
Never average duplicate observations away. Unknown IDs, malformed fields, mixed
pins/devices, or out-of-range samples invalidate the input. Files are capped at
2 MiB (profile), 32 MiB (trace), 64 epochs, 4,096 expected contacts per epoch and
8,192 observations per lane; the reader refuses a final symlink or non-regular file.

Positive signed offset means audio is later than picture. Negative means audio
is earlier than picture (both must still follow the accepted simulation event).
Report mean/min/max signed offsets, nearest-rank p95 absolute offset, maximum
absolute offset, offset range within the epoch (maximum drift), and the maximum
simulation-to-output delays. Tolerance checks include the declared combined
uncertainty, and two uncertainty intervals for drift. Each epoch is scored
separately so a successful reconnect cannot hide a failed hitch. Incomplete or
failed epochs fail the report. A calibration hash and device declaration do
not authenticate physical measurement or build provenance.

## Run and review

```sh
python3 Scripts/evaluate-av-timing.py frozen-profile.json capture-trace.json > av-report.json
```

Exit 0 = evaluator accepted all profile gates; exit 1 = failed/missing gate;
exit 2 = malformed input. The report binds both raw input digests, exact
engine/consumer/workload pins, device, scope, per-epoch counts and results;
`promotion: false` is unconditional. Retain the report and raw ledgers beside
the physical frame capture, never pass this as a replacement frame-ledger or
qualification dossier. Use the existing review gates in issue #5: calibrated
physical display/output checks, multiple frame/buffer profiles, independent
consumer, repeatable workload and measured recovery. Native capture
instrumentation, independently pinned visible animated contacts, and an
actual calibrated physical run remain outstanding; no platform or accuracy
claim is made by the evaluator alone.

The synthetic regression source `Scripts/test-evaluate-av-timing.py` describes
clean and known +30 ms delayed observations, early audio relative to picture,
duplicate/missing events, a missing recovery epoch, mixed revisions and an
invalid clock. It introduces no audio media or system recordings. The tests
must be run and their results recorded before merging; the PR's initial cloud
implementation was not executed at the owner's direction.
