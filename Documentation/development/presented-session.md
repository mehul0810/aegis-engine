# Native session preflight

Use this diagnostic with a pinned consumer and [ADR 0217](../adr/0217-release-evidence.md).
It does not certify a release. Record engine, game, lockfile, app, profile,
OS, GPU and display identities before the pilot. Keep the same build and
frozen thresholds for the pilot and all three measured sessions.

For new runtime release evidence, [prepare a frozen candidate](../adr/0266-bound-runtime-evidence.md)
before capture. Write its header before the lap rows and supply both
`--candidate-sha256` and `--session` to the evaluator. The headerless
command below remains available for a diagnostic pilot or legacy trace.

A consumer records one JSON line per complete drained lap. Use one-based
contiguous `lap`, `timestamps` in presented seconds, `residentBytes` at drain
and `gpuBytes` from the device at that same boundary. Require positive
strictly increasing timestamps across laps. Keep startup clears outside
the measured route and log them. Count every measured submission. Reject
occlusion, GPU failures, missing samples, stale frames and pauses at source.
The evaluator cannot detect omitted raw data or verify displayed content.

## Recording from a native host

Use the experimental `AegisPlatform.NativePresentedSession` on the main
actor. Create one writer per process with a new private directory that
already exists, the frozen candidate digest, the session ordinal and the
profile's exact frame count per lap. Set `pilot: true` for the short check
and `false` for the ordered release runs. The writer emits the binding
header immediately to a private staging file.

1. Arrange `defer { session.cancel() }` on every exit. After window startup
   and before the first measured submission, call
   `try session.monitorInterruptions(in: window)`. Observed changes to the
   window's occlusion, backing or screen, display reconfiguration, sleep
   and session deactivation invalidate the run. Keep checking visibility
   and fresh drawable identity at submission and callback. Notifications
   alone cannot establish continuous unobstructed visibility.
2. Validate the route, join every GPU completion to its positive
   `presentedTime` callback in submission order and drain each lap. Call
   `try session.appendDrainedLap(timestamps: times, device: device)` once
   with the original seconds. The writer samples current resident bytes
   and Metal allocation at this point. It retains only the current row
   and running counters. Stop immediately when the return value is true.
3. Complete the host's final checks and shutdown drain. Only then call
   `try session.finish()`. It publishes `trace.jsonl` exclusively in that
   directory and returns laps, frames and seconds for the completion log.
   Cancellation and ordinary failures discard the staging file. An abrupt
   process exit can leave a hidden partial file. Never resume it or count
   it as evidence. Use a new directory on retry.

The writer checks shape, timestamp order and the evaluator's collection
bounds. The host remains responsible for the supplied digest, device,
workload and callbacks. Only the evaluator scores performance. The
[five-frame replay pilot](replay-input-bundle.md#attended-replay-pilot)
exercises the same writer on a lab route.

## Evaluating a trace

Freeze a JSON limits file before the session. The example below targets
30 fresh FPS on a 22-frame route. Memory values are bytes.

```json
{"schemaVersion":1,"framesPerLap":22,"p99FrameMS":33.34,"minimumFPS":30,"peakResidentBytes":4294967296,"growthBytes":134217728}
```

Run the complete packaged workload under `/usr/bin/time -l`. Require exit
zero, the final completion marker and agreement on lap count and elapsed
time before accepting any comparison. Retain the entire log including
maximum resident set size. A partial trace from a failed process is invalid
even when its sample count is plausible.

```sh
python3 Scripts/evaluate-presented-session.py limits.json trace.jsonl --seconds 15 --maximum-rss "$RSS_BYTES"
```

Exit 2 means malformed or incomplete evidence. Exit 1 means measured
failure. Exit 0 means only that these measurements passed. After a passing
pilot use 1800, 1800 and 7200 seconds in separate processes with fresh
outputs. No skipped laps or concatenated runs. Duration uses first to
last presentation. Percentiles use nearest rank, including lap boundaries.
Growth is positive change from first to last drained RSS. Inspect intermediate
samples for leaks independently. GPU allocation is reported separately
from process RSS. Never add the two counters. Trace limits are 96 MiB,
32 KiB per line, at most 240 samples per second of the bounded duration
plus a 20 second completion allowance.

Inspect `intervalsOverP99Limit` and `longestOverLimitRun` even when
the percentile passes. They count individual intervals strictly above
the frozen p99 limit and the longest consecutive sequence across laps.
`firstWorstFrame` identifies the one-based frame ending the first maximum
interval. These diagnostics do not change acceptance criteria.

## Candidate pilot on 17 December 2026

The original consumer `2eea98238c4753fb9ab0d9ddec06df176ca6f03c` stopped
at the window guard before a complete lap. It did not identify which
window condition failed. Keep that incomplete attempt separate from the
following failed performance measurement.

| Field | Observed |
| --- | --- |
| AEGIS | `e9120d3af772dd4d349eb8b335482600d44eff26` |
| Consumer | `434adb577e8a99a4118438971e27e6ec3577be66` |
| Packaged executable SHA-256 | `17c4045a6338ed25e6d5da7cc4bd9aa788b78ed1d1dd78a51313f94da6c38d82` |
| Lock SHA-256 | `9f30d413b891d9732c2684c0dc7cd8fe8cca1d28e271e0bf44dd9de60b22cf2d` |
| Profile SHA-256 | `d288a28961224db6f85b429bb92643266c2eafadaea66d5c36306ed4bf06d1c3` |
| Trace SHA-256 | `fdecc40181f3bd596bd0b10ac70486000631ba4f54ce974b03b97ab37816c9da` |
| Hardware | Apple M1 Max, 32 GiB, macOS 27.0.1, 3456 × 2234 mode |
| Route | 1024 × 576 presented drawable, six paired sector crossings, 132 callbacks, 15.3833 s |
| Throughput | 8.516 FPS, failed 30 FPS minimum |
| Intervals | Median 125.00 ms, p95 and p99 166.67 ms, maximum 175.00 ms |
| RSS | Whole process maximum 649,838,592 bytes, drained endpoints 646,922,240 and 526,221,312 bytes |
| Device allocation | Sampled peak 451,166,208 bytes |

The packaged process exited successfully. Its neutral startup clear returned
zero separately. All 131 measured intervals exceeded 33.34 ms. Within-leg
medians were 83.33 ms outward and 150.00 ms returning (60 intervals each).
The harness waits for each callback. Profile direction-specific draw and GPU
work separately from that serial wait before attributing cost to the live
interactive scheduler. No prolonged runs, leak clearance or 4K result.

The ten [foundation scopes](functional-qualification-2026-12-17.md#foundation-release-inventory)
each reported different historical pins and missing release evidence when
checked against this pair. Short regressions, the generated headless recipe
and packaged restart comparisons do not replace those records.
